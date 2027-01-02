//! Opt-in quality-gated ray-tracing throttling for lower-core Apple Silicon GPUs
//! (off by default):
//!
//! - `WINMAC_RT_MAX_DIST=<meters>` (or `all:<meters>`): clamps hardware ray-query
//!   `TMax` to `<meters>` (and rejects rays with `TMin > <meters>`) in RT trace
//!   shaders. By default leaves shadow-ray shaders uncapped so distant building
//!   shadows do not clip; `all:<meters>` caps shadow-ray shaders too. Keys the
//!   shader cache per matching trace shader only.
//! - `WINMAC_RT_GI_CADENCE=<2..=4>` (default `1`): updates the world-space
//!   irradiance cache every Nth frame after initial warmup. On skipped frames,
//!   `CS_IrradianceCache_GatherVBuffer*` binds the empty top-level acceleration
//!   structure (so `GenerateShaderBins` writes zero groups for its
//!   `CS_RaytracingResolve` material bins) while `CS_IrradianceCache_Shade*`,
//!   `IntegrateIrradianceSH`, `ShadowTrace*`, and `SpatialFilter*` are skipped
//!   so persistent world-space probes retain the previous frame's converged GI.
//! - `WINMAC_RT_SKIP_ALPHA=1` (default `0`): binds the empty top-level
//!   acceleration structure to `CS_GatherAlphaVBuffer*` so divergent secondary
//!   alpha-tested foliage/fence RT rays miss cleanly with zero resolve hits.
//!
//! Plain std, so its tests run everywhere.

#![cfg_attr(not(windows), allow(dead_code))]

use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{OnceLock, RwLock};

use winmac_shader::emit::Options;

/// Warmup frames before `WINMAC_RT_GI_CADENCE` begins skipping frames so initial
/// world-load irradiance probes always populate completely.
const GI_WARMUP_FRAMES: u64 = 120;

/// Pipeline/shader role bits recorded once at shader creation when an opt-in
/// RT throttling switch is active.
pub(crate) const ROLE_IC_SHADE: u8 = 1;
pub(crate) const ROLE_IC_TRACE: u8 = 2;
pub(crate) const ROLE_ALPHA_TRACE: u8 = 4;

/// Distance cap rule parsed from `WINMAC_RT_MAX_DIST`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) enum MaxDist {
    Off,
    /// Caps GI, reflection, screen-probe, and VBuffer RT traces; leaves shadow-ray
    /// shaders uncapped so distant sun/local shadows do not clip.
    Indirect(f32),
    /// Caps all RT trace shaders, including shadow rays.
    All(f32),
}

fn parse_max_dist(raw: &str) -> MaxDist {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "0" || trimmed.eq_ignore_ascii_case("off") {
        return MaxDist::Off;
    }
    let (all, num) = match trimmed.split_once(':') {
        Some((scope, rest)) if scope.trim().eq_ignore_ascii_case("all") => (true, rest.trim()),
        Some(_) => return MaxDist::Off,
        None => (false, trimmed),
    };
    let Ok(dist) = num.parse::<f32>() else { return MaxDist::Off };
    if !dist.is_finite() || dist <= 0.0 {
        return MaxDist::Off;
    }
    if all { MaxDist::All(dist) } else { MaxDist::Indirect(dist) }
}

pub(crate) fn max_dist() -> MaxDist {
    static RULE: OnceLock<MaxDist> = OnceLock::new();
    *RULE.get_or_init(|| {
        let raw = std::env::var("WINMAC_RT_MAX_DIST").unwrap_or_default();
        let parsed = parse_max_dist(&raw);
        match parsed {
            MaxDist::Off if !matches!(raw.trim(), "" | "0" | "off" | "OFF") => {
                tracing::warn!(value = %raw, "WINMAC_RT_MAX_DIST: expected positive meters or all:<meters>; off");
            }
            MaxDist::Indirect(m) => {
                tracing::info!(meters = m, "WINMAC_RT_MAX_DIST={m}: clamping GI/reflection/probe RT ray distance to {m} m (shadows uncapped)");
            }
            MaxDist::All(m) => {
                tracing::info!(meters = m, "WINMAC_RT_MAX_DIST=all:{m}: clamping all RT ray queries (including shadows) to {m} m");
            }
            MaxDist::Off => {}
        }
        parsed
    })
}

fn parse_gi_cadence(raw: &str) -> u64 {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed == "0" || trimmed == "1" {
        return 1;
    }
    match trimmed.parse::<u64>() {
        Ok(n @ 2..=4) => n,
        _ => 1,
    }
}

pub(crate) fn gi_cadence() -> u64 {
    static CADENCE: OnceLock<u64> = OnceLock::new();
    *CADENCE.get_or_init(|| {
        let raw = std::env::var("WINMAC_RT_GI_CADENCE").unwrap_or_default();
        let n = parse_gi_cadence(&raw);
        if n > 1 {
            tracing::info!(
                cadence = n,
                "WINMAC_RT_GI_CADENCE={n}: updating world-space IrradianceCache GI every {n} frames after warmup"
            );
        } else if !matches!(raw.trim(), "" | "0" | "1") {
            tracing::warn!(value = %raw, "WINMAC_RT_GI_CADENCE: expected 1..=4; off");
        }
        n
    })
}

pub(crate) fn skip_alpha() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = crate::switch::on("WINMAC_RT_SKIP_ALPHA");
        if on {
            tracing::info!("WINMAC_RT_SKIP_ALPHA=1: binding empty TLAS to CS_GatherAlphaVBuffer* (secondary RT alpha foliage skipped)");
        }
        on
    })
}

fn is_rt_trace_program(name: &str, include_shadows: bool) -> bool {
    if name.contains("GatherVBuffer")
        || name.starts_with("CS_GatherAlphaVBuffer")
        || name.starts_with("CS_ScreenProbes_TraceRays")
        || name.starts_with("CS_RaytraceVBuffer")
        || name.starts_with("CS_PPR_Raytrace")
    {
        return true;
    }
    include_shadows
        && (name.contains("ShadowTrace")
            || name.starts_with("CS_RaytraceShadows")
            || name.starts_with("CS_GenerateShadowMasks_Raytraced")
            || name.starts_with("CS_LaserLightShadowRaytracing"))
}

/// Applies `WINMAC_RT_MAX_DIST` only to matching RT trace compute containers so
/// non-RT shaders keep their existing cache keys unchanged.
pub(crate) fn options_for(options: Options, container: &[u8]) -> Options {
    options_for_rule(options, container, max_dist())
}

fn options_for_rule(options: Options, container: &[u8], rule: MaxDist) -> Options {
    let (meters, include_shadows) = match rule {
        MaxDist::Off => return options,
        MaxDist::Indirect(m) => (m, false),
        MaxDist::All(m) => (m, true),
    };
    let Some(name) = crate::ray_skip::program_name(container) else {
        return options;
    };
    if !is_rt_trace_program(&name, include_shadows) {
        return options;
    }
    Options { ray_max_dist: Some(meters.to_bits()), ..options }
}

fn classify_program(name: &str) -> u8 {
    let mut role = 0u8;
    if name.starts_with("CS_IrradianceCache_GatherVBuffer")
        || name.starts_with("CS_IrradianceCache_ShadowTrace")
    {
        role |= ROLE_IC_TRACE;
    }
    if name.starts_with("CS_IrradianceCache_Shade")
        || name.starts_with("CS_IrradianceCache_GatherCopy")
        || name.starts_with("CS_IrradianceCache_ShadowTrace")
        || name.starts_with("CS_IrradianceCache_IntegrateIrradianceSH")
        || name.starts_with("CS_IrradianceCache_SpatialFilter")
    {
        role |= ROLE_IC_SHADE;
    }
    if name.starts_with("CS_GatherAlphaVBuffer") {
        role |= ROLE_ALPHA_TRACE;
    }
    role
}

static ROLES: OnceLock<RwLock<HashMap<String, u8>>> = OnceLock::new();
static SKIPPED_GI: AtomicU64 = AtomicU64::new(0);
static SKIPPED_ALPHA: AtomicU64 = AtomicU64::new(0);

fn roles_map() -> &'static RwLock<HashMap<String, u8>> {
    ROLES.get_or_init(|| RwLock::new(HashMap::new()))
}

/// Records the RT throttle role of compute shader `hash` once when its
/// container is registered (no-op when both runtime switches are off).
pub(crate) fn note_program(stage: &str, hash: &str, container: &[u8]) {
    if stage != "compute" || (gi_cadence() <= 1 && !skip_alpha()) {
        return;
    }
    let Some(name) = crate::ray_skip::program_name(container) else {
        return;
    };
    let role = classify_program(&name);
    if role == 0 {
        return;
    }
    roles_map().write().unwrap_or_else(|e| e.into_inner()).insert(hash.to_owned(), role);
}

/// Combined role bits for a pipeline's shaders (computed once at pipeline creation).
pub(crate) fn pipeline_role<'a>(hashes: impl Iterator<Item = &'a str>) -> u8 {
    if gi_cadence() <= 1 && !skip_alpha() {
        return 0;
    }
    let map = roles_map().read().unwrap_or_else(|e| e.into_inner());
    let mut role = 0u8;
    for h in hashes {
        if let Some(&r) = map.get(h) {
            role |= r;
        }
    }
    role
}

fn is_gi_skip_frame(frame: u64, cadence: u64) -> bool {
    cadence > 1 && frame >= GI_WARMUP_FRAMES && !frame.is_multiple_of(cadence)
}

/// Whether the current frame skips `IrradianceCache` GI updates under `WINMAC_RT_GI_CADENCE`.
pub(crate) fn gi_skip_frame() -> bool {
    let cadence = gi_cadence();
    if cadence <= 1 {
        return false;
    }
    is_gi_skip_frame(crate::frame::current(), cadence)
}

/// Whether a compute pipeline with cached `role` bits (`MetalPipeline::rt_role`)
/// should bind the empty top-level acceleration structure on the current dispatch
/// (`WINMAC_RT_SKIP_ALPHA=1` or skipped `WINMAC_RT_GI_CADENCE` frame). Zero-lock
/// on the dispatch path.
pub(crate) fn empty_for_role(role: u8, hash: &str) -> bool {
    if role == 0 {
        return false;
    }
    if (role & ROLE_ALPHA_TRACE) != 0 && skip_alpha() {
        if SKIPPED_ALPHA.fetch_add(1, Ordering::Relaxed) == 0 {
            tracing::info!(hash, "WINMAC_RT_SKIP_ALPHA=1: first CS_GatherAlphaVBuffer* bound to empty TLAS");
        }
        return true;
    }
    let cadence = gi_cadence();
    if (role & ROLE_IC_TRACE) != 0 && is_gi_skip_frame(crate::frame::current(), cadence) {
        if SKIPPED_GI.fetch_add(1, Ordering::Relaxed) == 0 {
            tracing::info!(hash, cadence, "WINMAC_RT_GI_CADENCE: first IrradianceCache trace bound to empty TLAS on skipped frame");
        }
        return true;
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_max_dist_and_cadence() {
        assert_eq!(parse_max_dist(""), MaxDist::Off);
        assert_eq!(parse_max_dist("0"), MaxDist::Off);
        assert_eq!(parse_max_dist("off"), MaxDist::Off);
        assert_eq!(parse_max_dist("-10"), MaxDist::Off);
        assert_eq!(parse_max_dist("NaN"), MaxDist::Off);
        assert_eq!(parse_max_dist("80"), MaxDist::Indirect(80.0));
        assert_eq!(parse_max_dist(" 120.5 "), MaxDist::Indirect(120.5));
        assert_eq!(parse_max_dist("all:90"), MaxDist::All(90.0));
        assert_eq!(parse_max_dist("other:90"), MaxDist::Off);

        assert_eq!(parse_gi_cadence(""), 1);
        assert_eq!(parse_gi_cadence("1"), 1);
        assert_eq!(parse_gi_cadence("2"), 2);
        assert_eq!(parse_gi_cadence("3"), 3);
        assert_eq!(parse_gi_cadence("4"), 4);
        assert_eq!(parse_gi_cadence("5"), 1);
        assert_eq!(parse_gi_cadence("bad"), 1);
    }

    #[test]
    fn classifies_irradiance_and_alpha_programs_without_touching_readers() {
        assert_eq!(classify_program("CS_IrradianceCache_GatherVBuffer_WithFar_cc76bb5a"), ROLE_IC_TRACE);
        assert_eq!(classify_program("CS_IrradianceCache_Shade_823aad37"), ROLE_IC_SHADE);
        assert_eq!(classify_program("CS_IrradianceCache_IntegrateIrradianceSH_cb05754f"), ROLE_IC_SHADE);
        assert_eq!(classify_program("CS_IrradianceCache_SpatialFilter_Separable_4e4e8408"), ROLE_IC_SHADE);
        assert_eq!(classify_program("CS_IrradianceCache_ShadowTrace_WithFar_ad5ad774"), ROLE_IC_TRACE | ROLE_IC_SHADE);
        assert_eq!(classify_program("CS_GatherAlphaVBuffer_WithFar_e491b82f"), ROLE_ALPHA_TRACE);
        // Readers, table maintenance, and bin generators must NEVER be throttled.
        for kept in [
            "CS_LightMixer_SampleIrradianceCache_72e643bc",
            "CS_IrradianceCache_UpdateVirtualTable_f1ac830c",
            "CS_IrradianceCache_GenerateShaderBins_700a079e",
            "CS_IrradianceCache_GenerateArgs_dd7b4baa",
            "CS_RaytracingResolve_a463d683",
            "CS_Primary_Shade_e186f854",
        ] {
            assert_eq!(classify_program(kept), 0, "{kept}");
        }
    }

    #[test]
    fn max_dist_targets_only_trace_shaders_and_keys_cache() {
        let base = Options::default();
        let gather = b"\0CS_IrradianceCache_GatherVBuffer_WithFar_cc76bb5a_Wrapped\0";
        let shadow = b"\0CS_RaytraceShadows_Mixed_22f3acbc_Wrapped\0";
        let blur = b"\0CS_GaussianBlur_Wrapped\0";

        let g_ind = options_for_rule(base, gather, MaxDist::Indirect(80.0));
        let g_100 = options_for_rule(base, gather, MaxDist::Indirect(100.0));
        assert_eq!(g_ind.ray_max_dist, Some(80.0f32.to_bits()));
        assert_eq!(g_100.ray_max_dist, Some(100.0f32.to_bits()));
        #[cfg(any(windows, target_os = "macos"))]
        {
            let k_base = crate::shader_cache::translation_build(base);
            let k_80 = crate::shader_cache::translation_build(g_ind);
            let k_100 = crate::shader_cache::translation_build(g_100);
            assert_ne!(k_80, k_base);
            assert_ne!(k_100, k_base);
            assert_ne!(k_80, k_100);
        }

        // Shadow trace stays uncapped under Indirect, capped under All.
        assert_eq!(options_for_rule(base, shadow, MaxDist::Indirect(80.0)).ray_max_dist, None);
        assert_eq!(options_for_rule(base, shadow, MaxDist::All(80.0)).ray_max_dist, Some(80.0f32.to_bits()));

        // Non-RT shaders stay untouched so their disk cache is not disturbed.
        assert_eq!(options_for_rule(base, blur, MaxDist::All(80.0)).ray_max_dist, None);
    }

    #[test]
    fn gi_cadence_respects_warmup_and_modulo() {
        assert!(!is_gi_skip_frame(0, 2));
        assert!(!is_gi_skip_frame(119, 2));
        assert!(!is_gi_skip_frame(120, 2));
        assert!(is_gi_skip_frame(121, 2));
        assert!(!is_gi_skip_frame(122, 2));
        assert!(is_gi_skip_frame(121, 3));
        assert!(is_gi_skip_frame(122, 3));
        assert!(!is_gi_skip_frame(123, 3));
        assert!(!is_gi_skip_frame(121, 1));
    }
}
