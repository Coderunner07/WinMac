//! The programs whose lanes go round the work they do not need (`WINMAC_LANE_BRANCHES=1|rt|rt-all|<hashes>`; off by default).
//!
//! Matching programs get one more clean-up pass over their translation (`winmac_shader::emit::clean::LANES`): what only
//! some lanes need is run behind those lanes' own branch, where a lane outside computed it too and threw it away. Exact.
//! - `1`: the original four programs (sun shadow tiles and three screen-probe/final-gather passes).
//! - `rt`: those four plus the hottest ray-traced shading and reflection-resolve passes (`CS_Primary_Shade`,
//!   `CS_IrradianceCache_Shade`, and the top `CS_RaytracingResolve` variants).
//! - `rt-all`: `rt` plus every `CS_RaytracingResolve*`, `CS_IrradianceCache_Shade*`, `CS_Primary_Shade*`,
//!   `CS_FinalGather*`, and `CS_ScreenProbes_TemporalResolve*` variant matched by embedded program name.
//! - `<hash>[,<hash>...]`: explicit comma-separated 16-hex shader hashes.
//!
//! It needs the other passes (`WINMAC_SHADER_CLEAN=1`): code nothing reads would keep its operands where they are.

use std::sync::OnceLock;

use winmac_shader::emit::{Options, clean};

/// Original four programs (`WINMAC_LANE_BRANCHES=1`).
const PROGRAMS: [&str; 4] = [
    "191ecaed66eea3b1", // CS_ShadowRenderTiledCascades
    "2dc364df5d3278b8", // FinalGather_0_1_1_0
    "940c2635dc1312f4", // FinalGather_1_1_1_0
    "34fb51b8a0312e82", // CS_ScreenProbes_TemporalResolve_ReflectiveCaustics
];

/// Additional hot RT shading and reflection-resolve programs (`WINMAC_LANE_BRANCHES=rt`).
const RT_PROGRAMS: [&str; 20] = [
    "2fe078146e7045ff", // CS_Primary_Shade
    "a53a7977fe762268", // CS_IrradianceCache_Shade
    "a5dcdb5ab74beaeb", // CS_RaytracingResolve_a463d683
    "d3a9cedce74d91ce", // CS_RaytracingResolve_c2566347
    "2bf91065944bcff4", // CS_RaytracingResolve_f1ab080b
    "231d2daa66789312", // CS_RaytracingResolve_ae7b7f3c
    "a47d0bb7c7e1e8ca", // CS_RaytracingResolve_a26571a0
    "f3c00fa863debb3b", // CS_RaytracingResolve_a26571a0
    "eb47e845b2cb0eba", // CS_RaytracingResolve_ae7b7f3c
    "3b9d6c2ddaae83d8", // CS_RaytracingResolve_ae7b7f3c
    "46539424133f9b74", // CS_RaytracingResolve_c6735e5f
    "ccb2ef0f61223a15", // CS_RaytracingResolve_bfd1648e
    "230256e20bfd61ab", // CS_RaytracingResolve_ae7b7f3c
    "9d4962b03185c07b", // CS_RaytracingResolve_ae7b7f3c
    "ad8767d2da8435b8", // CS_RaytracingResolve_ae7b7f3c
    "d0130073bb6f7a7d", // CS_RaytracingResolve_ae7b7f3c
    "464f5ba0daa4d1bb", // CS_RaytracingResolve_bfd1648e
    "aac91f96d7555409", // CS_RaytracingResolve_ae7b7f3c
    "479975ca9ff7e370", // CS_RaytracingResolve_c5cb017e
    "a2352b9e2e9687eb", // CS_RaytracingResolve_ae7b7f3c
];

#[derive(Debug, Clone, PartialEq, Eq)]
enum Rule {
    Off,
    Base,
    Rt,
    RtAll,
    List(Vec<String>),
}

fn is_explicit_off(trimmed: &str) -> bool {
    trimmed.is_empty()
        || trimmed == "0"
        || trimmed.eq_ignore_ascii_case("false")
        || trimmed.eq_ignore_ascii_case("no")
        || trimmed.eq_ignore_ascii_case("off")
}

fn parse_rule_checked(raw: &str) -> (Rule, Vec<String>) {
    let trimmed = raw.trim();
    if is_explicit_off(trimmed) {
        return (Rule::Off, Vec::new());
    }
    if trimmed == "1"
        || trimmed.eq_ignore_ascii_case("true")
        || trimmed.eq_ignore_ascii_case("yes")
        || trimmed.eq_ignore_ascii_case("on")
    {
        return (Rule::Base, Vec::new());
    }
    if trimmed.eq_ignore_ascii_case("rt") || trimmed == "2" {
        return (Rule::Rt, Vec::new());
    }
    if trimmed.eq_ignore_ascii_case("rt-all") || trimmed == "3" {
        return (Rule::RtAll, Vec::new());
    }
    let mut list = Vec::new();
    let mut rejected = Vec::new();
    for item in trimmed.split(',') {
        let token = item.trim();
        if token.is_empty() {
            continue;
        }
        let lower = token.to_ascii_lowercase();
        if lower.len() == 16 && lower.bytes().all(|b| b.is_ascii_hexdigit()) {
            list.push(lower);
        } else {
            rejected.push(token.to_string());
        }
    }
    if list.is_empty() { (Rule::Off, rejected) } else { (Rule::List(list), rejected) }
}

#[cfg(test)]
fn parse_rule(raw: &str) -> Rule {
    parse_rule_checked(raw).0
}

fn rule() -> &'static Rule {
    static RULE: OnceLock<Rule> = OnceLock::new();
    RULE.get_or_init(|| {
        let raw = std::env::var("WINMAC_LANE_BRANCHES").unwrap_or_default();
        let (parsed, rejected) = parse_rule_checked(&raw);
        match &parsed {
            Rule::Off => {
                if !is_explicit_off(raw.trim()) {
                    tracing::warn!(
                        value = %raw,
                        "WINMAC_LANE_BRANCHES: unrecognized value (expected 0|1|rt|rt-all or comma-separated 16-hex hashes); off"
                    );
                }
            }
            Rule::Base => tracing::info!(
                programs = PROGRAMS.len(),
                "WINMAC_LANE_BRANCHES=1: programs whose lanes go round what they do not need (WINMAC_SHADER_CLEAN)"
            ),
            Rule::Rt => tracing::info!(
                programs = PROGRAMS.len() + RT_PROGRAMS.len(),
                "WINMAC_LANE_BRANCHES=rt: sun shadow, final gather, and hot RT shading programs get lane branches (WINMAC_SHADER_CLEAN)"
            ),
            Rule::RtAll => tracing::info!(
                "WINMAC_LANE_BRANCHES=rt-all: sun shadow, final gather, RT shading, and all CS_RaytracingResolve variants get lane branches (WINMAC_SHADER_CLEAN)"
            ),
            Rule::List(list) => {
                if !rejected.is_empty() {
                    tracing::warn!(
                        ?rejected,
                        "WINMAC_LANE_BRANCHES: ignoring invalid shader hash entries (expected 16 hex digits)"
                    );
                }
                tracing::info!(
                    programs = list.len(),
                    ?list,
                    "WINMAC_LANE_BRANCHES: listed programs get lane branches (WINMAC_SHADER_CLEAN)"
                );
            }
        }
        parsed
    })
}

/// `options` for the program whose container bytes are `bytes` and BLAKE3 is
/// `container()`. The shader cache's key follows, since it is made from the options.
pub(crate) fn options_for(options: Options, bytes: &[u8], container: impl FnOnce() -> [u8; 32]) -> Options {
    let r = rule();
    if options.shader_clean == 0 || *r == Rule::Off {
        return options;
    }
    own_branches_for_bytes(options, bytes, &container(), r)
}

fn matches_rt_name(name: &str) -> bool {
    name.starts_with("CS_RaytracingResolve")
        || name.starts_with("CS_IrradianceCache_Shade")
        || name.starts_with("CS_Primary_Shade")
        || name.starts_with("CS_FinalGather")
        || name.starts_with("FinalGather_")
        || name.starts_with("CS_ScreenProbes_TemporalResolve")
}

fn matches_rule(hash16: &str, bytes: &[u8], rule: &Rule) -> bool {
    match rule {
        Rule::Off => false,
        Rule::Base => PROGRAMS.contains(&hash16),
        Rule::Rt => PROGRAMS.contains(&hash16) || RT_PROGRAMS.contains(&hash16),
        Rule::RtAll => {
            PROGRAMS.contains(&hash16)
                || RT_PROGRAMS.contains(&hash16)
                || crate::ray_skip::program_name(bytes).as_deref().is_some_and(matches_rt_name)
        }
        Rule::List(list) => list.iter().any(|h| h == hash16),
    }
}

fn own_branches_for_bytes(options: Options, bytes: &[u8], container: &[u8; 32], rule: &Rule) -> Options {
    if options.shader_clean == 0 || !matches_rule(&blake3::Hash::from(*container).to_hex()[..16], bytes, rule) {
        return options;
    }
    Options { shader_clean: options.shader_clean | clean::LANES, ..options }
}

#[cfg(test)]
fn own_branches_for(options: Options, container: &[u8; 32], rule: &Rule) -> Options {
    own_branches_for_bytes(options, &[], container, rule)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A container's hash that starts with these 16 digits.
    fn hash(name: &str) -> [u8; 32] {
        let mut h = [7; 32];
        for (b, at) in h.iter_mut().zip((0..16).step_by(2)) {
            *b = u8::from_str_radix(&name[at..at + 2], 16).expect("two hex digits");
        }
        h
    }

    /// The four programs get the pass under `1`, RT shading joins under `rt`, and arbitrary hashes under a list.
    #[test]
    fn only_the_four_programs_get_their_own_branches() {
        let key = crate::shader_cache::translation_build;
        let plain = Options { shader_clean: clean::ALL, ..Options::default() };
        for name in PROGRAMS {
            let with = own_branches_for(plain, &hash(name), &Rule::Base);
            assert_eq!(with.shader_clean, clean::ALL | clean::LANES, "{name}");
            assert_ne!(key(with), key(plain), "{name}");
            let off = own_branches_for(Options::default(), &hash(name), &Rule::Base);
            assert_eq!(key(off), key(Options::default()), "{name}");
        }
        assert_eq!(key(own_branches_for(plain, &hash("0123456789abcdef"), &Rule::Base)), key(plain));
        assert_eq!(key(own_branches_for(plain, &hash(RT_PROGRAMS[0]), &Rule::Base)), key(plain));
        for name in RT_PROGRAMS {
            let with = own_branches_for(plain, &hash(name), &Rule::Rt);
            assert_eq!(with.shader_clean, clean::ALL | clean::LANES, "{name}");
        }
        assert_eq!(parse_rule("0"), Rule::Off);
        assert_eq!(parse_rule("off"), Rule::Off);
        assert_eq!(parse_rule("false"), Rule::Off);
        assert_eq!(parse_rule("1"), Rule::Base);
        assert_eq!(parse_rule("true"), Rule::Base);
        assert_eq!(parse_rule("yes"), Rule::Base);
        assert_eq!(parse_rule("on"), Rule::Base);
        assert_eq!(parse_rule("rt"), Rule::Rt);
        assert_eq!(parse_rule("2"), Rule::Rt);
        assert_eq!(parse_rule("rt-all"), Rule::RtAll);
        assert_eq!(parse_rule("3"), Rule::RtAll);
        assert_eq!(parse_rule("rtall"), Rule::Off);
        let unhashed = hash("0123456789abcdef");
        let resolve_bytes = b"\0CS_RaytracingResolve_c2566347_Wrapped\0";
        let blur_bytes = b"\0CS_GaussianBlur_Wrapped\0";
        assert_eq!(
            own_branches_for_bytes(plain, resolve_bytes, &unhashed, &Rule::RtAll).shader_clean,
            clean::ALL | clean::LANES
        );
        assert_eq!(
            own_branches_for_bytes(plain, blur_bytes, &unhashed, &Rule::RtAll).shader_clean,
            clean::ALL
        );
        let custom = parse_rule("0123456789abcdef");
        assert_eq!(own_branches_for(plain, &hash("0123456789abcdef"), &custom).shader_clean, clean::ALL | clean::LANES);

        // Rejected values and mixed valid/invalid lists are surfaced for warning.
        assert_eq!(parse_rule_checked(""), (Rule::Off, Vec::new()));
        assert_eq!(parse_rule_checked("rtall"), (Rule::Off, vec!["rtall".to_string()]));
        assert_eq!(
            parse_rule_checked("0123456789abcde"),
            (Rule::Off, vec!["0123456789abcde".to_string()])
        );
        assert_eq!(
            parse_rule_checked("0123456789ABCDEF,badhash,0123456789abcdef0123"),
            (
                Rule::List(vec!["0123456789abcdef".to_string()]),
                vec!["badhash".to_string(), "0123456789abcdef0123".to_string()],
            )
        );
    }

    /// The pass is not one a mask of passes can ask for.
    #[test]
    fn no_mask_of_passes_has_it() {
        assert_eq!(clean::ALL & clean::LANES, 0);
    }
}
