# AMD Redstone frame generation for WinMac

AMD's frame generation of the FidelityFX SDK 2.4.0 ("ML Frame Generation 4.0.2", part of what AMD calls
Redstone) makes the picture between two rendered ones with two neural networks. It is the default for
generated frames on Apple family 9 (M3, M4) and later with native ARM64 Wine, once its networks for the Neural Engine are made
and tested for the output size. **Everywhere else MetalFX is**, and without this folder nothing changes.

Nothing of AMD's is in this repository. `install.sh` takes what it needs from AMD's own file, on your Mac.

## Install

In WinMac.app: **Setup → AMD Redstone → Install AMD Redstone**, then **Settings → Picture → Frame generation → AMD
Redstone**. The panel names what it downloads and asks first, and says when a new version of WinMac needs the files
prepared again. From a terminal:

```sh
sh tools/macos/redstone/install.sh
```

It says what it is about to do and asks before it loads anything. It needs macOS 26 or newer on Apple silicon and the
Xcode command line tools (`xcode-select --install`).

| What is loaded | From | Size | Licence |
| --- | --- | --- | --- |
| `amd_fidelityfx_framegeneration_vk.dll` of the FidelityFX SDK 2.4.0, and its licence text | AMD's repository on GitHub | 37 MB | MIT, as AMD's licence text says for this file |
| the source of SPIRV-Cross, tag `vulkan-sdk-1.4.363.0`, only if no `spirv-cross` on this Mac fits | Khronos' repository on GitHub | 3 MB | Apache 2.0 |

Every file has a fixed size and SHA-256 in `setup.py`. The DLL is read, never run, and deleted afterwards.

The result is in `~/Library/Application Support/WinMac/redstone`:

- `amd/`: the model, the 14 programs (SPIR-V) and AMD's licence text, all from that file;
- `picture*.metal`, `clean.metal`: Metal text that SPIRV-Cross makes of those programs, adapted by `picture.py`;
- `net-m5.metal`, `net-simd.metal`: kernels of our own for the layers of the networks (`net_text.py`): one set for the
  matrix units of the M5 (Apple family 10), one for M1 to M4 (families 7 to 9);
- `weights-*.bin`: the weights in the order those kernels read them; `plan.json`: which program runs when, on what;
- `redstone.json`: a checksum of each file, the version of the converter, and the result of the test on this Mac;
- `tool/`: the `spirv-cross` that fits, so a later version of the converter needs no download;
- `neural/`: only after `--neural`, see below.

Do not pass this folder on without `amd/LICENSE.txt`.

## Commands

| Command | |
| --- | --- |
| `install.sh` | Loads, converts, tests. Run again, it does only what is missing: a folder of another version is made anew from its own `amd/` without a download. `--yes` skips the question |
| `install.sh --dll FILE [--licence FILE] [--spirv-src FOLDER]` | Takes files you have already, with the same checks. They stay where they are |
| `install.sh --from FOLDER` | Makes it from the `amd/` of another such folder |
| `install.sh --check` | Exit code 0 ready, 1 missing, 3 made by another version, 4 incomplete or not tested on this chip |
| `install.sh --neural 2304x1440` | Writes the two networks for the Neural Engine, for one output size, and tests them there. 0 good, 2 the test failed |
| `install.sh --neural-ready 2304x1440` | 0 good for this chip and this build of macOS, 1 has to be made, 2 the test failed here |
| `install.sh --remove` | Deletes the folder, after a question |

Output sizes: 1280x720, 1664x936, 1920x1080, 2560x1440, 3840x2160; 1728x1080, 1920x1200, 2304x1440, 2560x1600,
3456x2160; 2560x1080, 3440x1440, 3840x1600. Each is written once, in `layout.py`. Above 3840x2160 AMD uses another
network, which is not converted.

By hand: `smoke.sh FOLDER [--size 2304x1440] [--render 1536x960] [--neural]` tests a folder on the graphics chip, and
`neural.sh FOLDER --size 2304x1440` tests the networks on the Neural Engine.

## Switches

| Switch | |
| --- | --- |
| `WINMAC_REDSTONE_FG=1` | Redstone makes the generated frames. Off by default: MetalFX does |
| `WINMAC_REDSTONE_ROOT=/folder` | Where the files are, if not in the folder above. The same variable tells `install.sh` where to put them |
| `WINMAC_REDSTONE_NEURAL=1` | Both networks run on the Neural Engine, if `--neural` made and tested them for this output, this chip and this macOS. Only in ARM64 mode: macOS gives the Neural Engine to no program under Rosetta |
| `WINMAC_REDSTONE_CLEAN=1` | An experiment: a last step of our own in place of AMD's. Only for 1280x720 shown at 1920x1080 |

`docs/tuning.md` has the defaults for each Apple family.

## Tests

`tools/macos/tests/redstone-convert.sh` needs neither AMD's file nor the graphics chip. With
`REDSTONE_DLL=/path/to/the.dll` and `REDSTONE_SPIRV_CROSS=/path/to/spirv-cross` it tests the real conversion as well,
which takes longer.
