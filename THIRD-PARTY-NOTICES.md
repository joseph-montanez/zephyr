# Third-Party Notices

Zephyr is licensed under the GNU General Public License v3.0 (see
`LICENSE`). The native DWG implementation in
`Engine/EngineAsBuilt/Sources/ZephyrCore/DWG/` is a Swift port derived
from the following projects; their license texts apply to the ported
material as noted per file.

## acadrust (MPL-2.0)

The DWG container readers/writers (AC1015/AC1018/AC1021/AC1024+),
bit-stream codecs, LZ77 compressors/decompressors, Reed–Solomon and
CRC implementations, object/entity/table codecs, and the pre-R13
(AC1009/AC1006) byte-aligned codec were ported from
[acadrust](https://github.com/hakanaktt/acadrust) by Hakan Aktt,
licensed under the Mozilla Public License 2.0.

## ACadSharp (MIT)

acadrust's DWG implementation is itself derived from
[ACadSharp](https://github.com/DomCR/ACadSharp), licensed under the
MIT License. Format constants, stream layouts, and several algorithms
in the ported code originate from ACadSharp.

## Open Design Alliance DWG specifications

File-format structure (section/page maps, R2007 Reed–Solomon layout,
header/check-data layout) follows the publicly available ODA DWG
specification documents as implemented by the projects above. No ODA
code or SDK material is included; the ODA File Converter is used only
as an external validation tool during development and testing.
