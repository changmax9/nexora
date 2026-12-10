# Third-party notices

Nexora can download and run the following upstream components during
local development. They are not stored in this source repository.

## Mihomo

- Project: https://github.com/MetaCubeX/mihomo
- License: GNU General Public License v3.0
- Purpose: proxy core and controller API

## Meta Rules Dat

- Project: https://github.com/MetaCubeX/meta-rules-dat
- License: see the upstream repository
- Purpose: GeoIP, GeoSite, ASN, and metadata used by Mihomo rules

Nexora builds Mihomo from the upstream v1.19.34 commit with the security changes in script/patches/mihomo-v1.19.34-security.patch. The release includes its corresponding source archive. Geo databases are downloaded from upstream releases.
