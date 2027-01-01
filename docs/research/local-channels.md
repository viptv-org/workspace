# US local channels by ZIP code: geographic resolution, call-sign matching, guide APIs, and lineup integration

Research date: 2027-01-01. Scope: determine how VIPTV can add US local
broadcast affiliates (ABC, CBS, NBC, FOX, CW, PBS, ION, MyNetworkTV,
Telemundo, Univision, and key multicast subchannels) by ZIP code with IP
geolocation as an optional default, match provider streams by exact affiliate
call sign, fill missing listings from a reliable guide source, and apply the
result both **non-destructively** (without rebuilding an existing lineup) and
**optionally inside Rebuild Lineup**. These are research findings and open
questions, not an approved product specification.

Empirical provider figures below were measured read-only against local VIPTV
catalog snapshots and four newly evaluated Xtream candidate catalogs (no video
streams were opened). Provider hosts, credentials, and raw user channel lists
are omitted; only aggregate metrics, anonymized labels, public FCC facility
records, and synthetic patterns are recorded here.

---

## Executive summary

| Problem | Recommended approach | Why |
| --- | --- | --- |
| **ZIP → coordinates, county, state** | Bundle **US Census 2025 ZCTA Gazetteer + 2020 ZCTA-County** overlaid with **GeoNames `US.txt`** (CC BY 4.0) for non-ZCTA PO Box / unique ZIPs (~400 KB gzipped, 41,488 US ZIPs) | Census ZCTAs are public domain but omit 7,846 PO Box / unique USPS ZIPs; GeoNames fills them offline with zero runtime API calls. |
| **IP location (optional default)** | Read **Cloudflare Managed Transform** visitor location headers (`cf-postal-code`, `cf-iplatitude`, `cf-iplongitude`, `cf-metro-code`, `cf-ipcity`, `cf-region-code`) behind an explicit opt-in flag (`VIPTV_TRUST_CF_GEO_HEADERS`); **pre-fill editable input only** | Available on **all Cloudflare plans including Free** (VIPTV already runs behind Cloudflare Tunnel), zero third-party IP leak. Exact US IP-to-ZIP accuracy is only ~15% (MaxMind benchmark), so IP must never silently lock locals. |
| **ZIP → local stations (solving rural / no-direct-station ZIPs)** | **Offline FCC LMS + FCC NLSC Contours** (~624 KB gzipped total): (1) point-in-polygon against FCC Noise-Limited Service Contours (47 CFR § 73.619), (2) infer primary market via FCC `nielsen_dma_rank` and include that market's full major-network roster, (3) optional **Nearby markets / radius** toggle (e.g. 65 mi) for border counties like `49036`, (4) **adaptive rural fallback** expanding until all Big-4 + PBS are filled, (5) optional **Whole state** mode | 90.8% of US ZCTAs have zero full-power/Class-A transmitters within 5 mi; 34.8% have zero within 25 mi. Pure county fails rural counties with zero in-county transmitters (`49036` Branch County, MI); whole-state floods large states and misses cross-border markets. FCC NLSC + market expansion is 100% public domain, avoids Nielsen DMA county-map licensing, runs in <1 ms offline, and rescues flagship affiliates outside contour range (e.g. `WGVU`, `WZZM` for `49036`). |
| **Provider stream matching** | **Broadcast-context-aware exact FCC call-sign + subchannel/network matcher** against the 3,143 active FCC K/W base call signs (name first, verified US-local `epg_channel_id` fallback, overriding conflicting provider EPG IDs) | `live-match/src/callsign.rs` currently misses **58%–98.6%** of real local streams because 60.4% use bare trailing call signs (`MI \| Kalamazoo \| CBS 3 WWMT`) rather than dashes/parens. `matcher.rs`'s `CALLSIGN_DENYLIST` traps **13 real FCC stations** including `WOOD` (Grand Rapids NBC 8) and `WISE` (Fort Wayne CW 33). Across tested catalogs, **172 distinct FCC stations** carry ≥2 Big-6 networks across subchannels (`WPTA` ABC/NBC, `WSBT` CBS/FOX, `WOTV` ABC/CW), and up to **11.1%** of provider local `epg_channel_id`s point to the *wrong* call sign. |
| **Reliable guide (EPG) fill (100% free, zero user API keys)** | **Zero-config free stack**: (1) provider schedule only when its call sign does not conflict with stream call sign, (2) **`epgshare01/US_LOCALS1`** (already in VIPTV — **99.3%–100.0%** primary call-sign coverage, $0, zero user setup), (3) **optional server-side cached fallback** to Gracenote's widget grid (`getPostalCodeProviders` + `api/grid` with configurable `aid=orbebb`, sequential 6h chunks cached 12–24h per lineup, used *only* when provider + `US_LOCALS1` miss a station or `.2`/`.3` subchannel) | Meets the **completely free, works-by-default, zero API keys** product goal. `epgshare01/US_LOCALS1` handles 99.3%–100% of primary US locals out of the box today; the rate-limited cached Gracenote fallback fills missing `.2`/`.3` subchannels (`WOTV-DT2` CW, `WGVU-DT2` PBS Kids) and cushions `epgshare01` outages, while degrading gracefully if Gracenote rotates `aid` or blocks an egress IP. (Paid licensed APIs like TV Media v4 remain documented below only as a future commercial reference, not a user requirement.) |
| **Lineup integration** | **Two complementary flows**: (1) **Non-destructive "Add local channels"** mirroring `gaps.rs` (snapshot → review/select → atomic insert into `live_lineup_channels` under category `Local` using virtual numbers `1–99` + single-batch undo, zero changes to `101–1609`), and (2) **optional `local_channels` config inside Rebuild Lineup** (`LineupMatchRequest`) so `Preview` and `Apply & Rebuild` include or preserve locals | `US_Combined.json` uses `101–1609` (`1–100` completely unused) and `lineup.rs:1464-1473` naturally sorts groups by `(cat_sort, min_ch_num, label)`, placing `Local` (`1–99`) cleanly at the top without colliding with existing numbers, favourites, or pins. |

---

## 1. The geographic problem: why rural and border ZIP codes break naive designs

### 1.1 Direct-station scarcity across all 33,791 US ZCTAs

Measured directly by joining the official **US Census 2025 ZCTA Gazetteer**
([2025_Gaz_zcta_national.zip](https://www2.census.gov/geo/docs/maps-data/data/gazetteer/2025_Gazetteer/2025_Gaz_zcta_national.zip),
33,791 ZCTAs) against the official **FCC LMS TV facility & transmitter location dump**
([lmsDatabase.html](https://enterpriseefiling.fcc.gov/dataentry/public/tv/lmsDatabase.html) /
`tv-study-custom.zip`, **1,780** active full-power `DTV` and **397** Class-A `DCA`
stations, 100% of full-power stations matched to transmitter coordinates):

- The 1,780 active full-power US TV stations are licensed to only **859 distinct
  `(city, state)` communities of license**, versus **~41,488 active USPS ZIP codes**
  (GeoNames `US.txt`) and **3,143 US counties/equivalents**.
- Exact distance from every US ZCTA internal point to the nearest FCC `DTV`/`DCA`
  transmitter and to all four major networks (ABC, CBS, NBC, FOX):

| Radius from ZCTA | ZCTAs with ZERO `DTV`/`DCA` transmitters | ZCTAs reaching ALL Big-4 networks |
| ---: | ---: | ---: |
| 5 mi | 30,691 (**90.8%**) | 333 (1.0%) |
| 10 mi | 25,497 (**75.5%**) | 1,322 (3.9%) |
| 15 mi | 20,233 (**59.9%**) | 2,863 (8.5%) |
| 25 mi | 11,747 (**34.8%**) | 6,566 (19.4%) |
| 35 mi | 6,112 (**18.1%**) | 10,940 (32.4%) |
| 50 mi | 2,185 (6.5%) | 17,951 (53.1%) |
| 60 mi | 1,215 (3.6%) | 22,259 (65.9%) |
| 75 mi | 603 (1.8%) | 26,946 (79.7%) |
| 100 mi | 278 (0.8%) | 30,565 (**90.5%**) |

Even at a 100-mile fixed radius, **9.5% of US ZCTAs** still fail to reach all
four major networks.

### 1.2 Stress-testing 18 diverse US ZIPs (and deep dive on `49036`)

Testing Census + FCC transmitter distances across metro, suburban, rural,
border, and ultra-remote ZIPs exposes every failure mode of naive rules:

| ZIP | Place | Big-6 ≤ 25 mi | Big-6 ≤ 65 mi (in-state / cross-state) | Distance to reach all Big-4 | Failure mode exposed |
| --- | --- | --- | --- | ---: | --- |
| `49036` | Coldwater, MI (Branch County) | 0 net / 0 stn | 6 net / 18 stn (**10 MI, 8 IN**) | 44.1 mi | **4-DMA border junction**, 0 in-county full-power stations |
| `49503` | Grand Rapids, MI | 3 net / 4 stn | 5 net / 10 stn (10 MI, 0 x-st) | 53.2 mi | Metro core; even Grand Rapids has WWMT/WOTV transmitters 50+ mi south |
| `49221` | Adrian, MI | 0 net / 0 stn | 6 net / 18 stn (12 MI, 6 OH) | 39.9 mi | Michigan county served heavily by Toledo, OH |
| `49855` | Marquette, MI (UP) | 4 net / 3 stn | 4 net / 3 stn (3 MI, 0 x-st) | 24.5 mi | Multicast small market (3 physical stations carry all Big-4) |
| `07030` | Hoboken, NJ | 6 net / 7 stn | 6 net / 11 stn (**4 NJ, 7 NY**) | 12.1 mi | Whole-state NJ breaks NYC-market viewers |
| `25414` | Charles Town, WV | 0 net / 0 stn | 6 net / 12 stn (**0 WV, 12 DC/MD/VA**) | 46.9 mi | **100% cross-border** (DC DMA); whole-state WV is completely wrong |
| `66101` | Kansas City, KS | 6 net / 6 stn | 6 net / 12 stn (**3 KS, 9 MO**) | 10.9 mi | Bi-state metro split |
| `28801` | Asheville, NC | 2 net / 3 stn | 6 net / 15 stn (**5 NC, 10 SC/TN**) | 33.5 mi | Cross-border Greenville-Spartanburg-Asheville DMA |
| `59001` | Absarokee, MT | 0 net / 0 stn | 4 net / 6 stn (6 MT, 0 x-st) | 69.2 mi | Rural Mountain West needs >65 mi |
| `89049` | Tonopah, NV | 0 net / 0 stn | **0 net / 0 stn** | **184.7 mi** | Fixed 65–100 mi radius returns empty |
| `58801` | Williston, ND | 3 net / 3 stn | 3 net / 3 stn (3 ND, 0 x-st) | **249.9 mi** | Missing 1 Big-4 network for 250 mi |
| `99723` | Utqiagvik, AK | 0 net / 0 stn | **0 net / 0 stn** | **718.8 mi** | Arctic remote; needs adaptive fallback to nearest market |

#### Case study: ZIP `49036` (Coldwater, Branch County, Michigan)

- **Census coordinates**: `41.9055° N, -85.0313° W`, **100% inside Branch County, MI**
  (County FIPS `26023`, `tab20_zcta520_county20_natl.txt`).
- **In-county full-power stations**: **Zero**.
- **Official broadcast market**: **Grand Rapids–Kalamazoo–Battle Creek** (DMA
  `563`, verified via Gracenote headends `USA-DITV563-DEFAULT` / `USA-DISH563-DEFAULT`
  and FCC LMS `nielsen_dma_rank = "Grand Rapids-Kalmzoo-B.Crk"`).
- **4-DMA junction**: Branch County borders Calhoun & St. Joseph Counties, MI
  (same DMA `563`), Hillsdale County, MI (**Lansing** DMA `551`), Steuben
  County, IN (**Fort Wayne** DMA `509`), and LaGrange County, IN (**South
  Bend–Elkhart** DMA `588`).
- **FCC Significantly Viewed List for Branch County, MI**
  ([fcc.gov/general/significantly-viewed-list](https://www.fcc.gov/general/significantly-viewed-list),
  47 CFR § 76.54): explicitly lists **both** home-DMA stations (`WWMT` CBS 3,
  `WOOD-TV` NBC 8, `WXMI` FOX 17, `WOTV` ABC 41) **and** neighboring Lansing
  stations (`WLNS-TV` CBS 6, `WILX-TV` NBC 10, `WSYM-TV` FOX 47).
- **RabbitEars & FCC LMS transmitter distances from `49036`**:
  - **27–59 mi (Home DMA + Lansing + Fort Wayne)**: `WXMI` Battle Creek DRT
    booster (FOX 17, 27.2 mi), `WGVK` (PBS 52, 42.4 mi), `WSYM-TV` (FOX 47,
    43.4 mi), `WILX-TV` (NBC 10, 43.9 mi), `WLNS-TV`/`WLAJ` (CBS 6 / ABC 53,
    44.1 mi channel-share tower), `WOTV` (ABC 41, 51.1 mi), `WZPX-TV` (ION 43,
    53.5 mi), `WFFT-TV` (FOX 55, 55.7 mi), `WFWA` (PBS 39, 56.0 mi), `WISE-TV`
    (CW 33, 56.1 mi), `WPTA` (ABC 21 / NBC 21.2, 56.1 mi), `WWMT` (CBS 3,
    56.5 mi), `WANE-TV` (CBS 15, 56.6 mi), `WOOD-TV` (NBC 8, 59.3 mi).
  - **62–65 mi (South Bend + East Lansing)**: `WNIT` (PBS 34, 63.0 mi),
    `WKAR-TV` (PBS 23, 63.4 mi), `WBND-LD` (ABC 57, 63.7 mi, low-power `LPD`),
    `WCWW-LD` (CW 25, 63.7 mi, low-power `LPD`), `WSBT-TV` (CBS 22 / FOX 22.2,
    64.3 mi), `WNDU-TV` (NBC 16, 64.3 mi).
  - **85–95 mi (Northern half of Home DMA)**: `WGVU-TV` (PBS 35, 85.1 mi —
    flagship of `WGVK` 52; returned as **Rank #1** by PBS's official ZIP API
    `https://localization.services.pbs.org/localize/zipcode/49036/`), `WZZM`
    (ABC 13, Grand Rapids, ~95 mi).

**Critical finding from comparing `49036` against real IPTV catalogs:**
- `WGVK` (Kalamazoo PBS 52, 42.4 mi, *inside* `49036`'s FCC signal contour) is
  carried by **0 of 6** tested provider catalogs; its northern flagship sister
  `WGVU` (Grand Rapids PBS 35, 85.1 mi, same market) is carried by **4 of 6**.
- `WOTV` (Battle Creek ABC 41, 51.1 mi, *inside* `49036`'s contour) is missing
  from two strong candidate accounts that *do* carry `WZZM` (Grand Rapids ABC
  13, 95 mi, same market).
- Therefore, **pure distance OR pure contour alone misses the very flagship
  affiliates IPTV providers actually carry**, while **whole-state (`Michigan`)**
  dumps 40+ stations across 9 markets (Detroit through Marquette 400 mi away)
  and excludes Fort Wayne / South Bend 56–64 mi away.

### 1.3 Comparing geographic strategies and the recommended offline algorithm

| Strategy | Rural / zero-station ZIP (`49036`) | Border ZIP (`25414` WV, `07030` NJ) | Ultra-remote (`89049` NV, `99723` AK) | Licensing / runtime cost | Verdict |
| --- | --- | --- | --- | --- | --- |
| **Direct ZIP / City** | Fails (0 stations) | Fails | Fails | Public domain | Unusable alone |
| **Direct County (licensed in county)** | Fails (0 in Branch County) | Fails | Fails | Public domain | Unusable alone |
| **Whole State** | Floods ~40+ MI stations; misses IN border | Wrong market (0 DC stations in WV) | Works (large area) | Public domain | Optional advanced mode only |
| **Fixed distance (e.g. 60 mi)** | Misses `WGVU`/`WZZM` (85–95 mi) and South Bend (64 mi); mixes 3 markets | Good | Fails (0 stations) | Public domain | Needs market + adaptive radius |
| **Nielsen County→DMA table** | Clean primary market (`563`), misses adjacent Lansing/IN unless expanded | Clean | Clean | **Proprietary / copyrighted** (*Nielsen v. Truck Ads*, N.D. Ill. 2011) | Legally encumbered without Nielsen license |
| **Recommended: FCC NLSC Contours + FCC Market Expansion + Optional Nearby Radius + Adaptive Fallback** | Primary DMA (`563`) auto-detected with full roster (`WWMT`, `WOOD`, `WOTV`, `WZZM`, `WXMI`, `WGVU`); optional **Nearby (65 mi)** adds Lansing + Fort Wayne + South Bend | Works cleanly across state lines | Auto-expands until all Big-4 + PBS found | **100% public domain / CC BY 4.0, ~1.0 MB gzipped offline, <1 ms** | **Recommended** |

#### Measured FCC Noise-Limited Service Contour (NLSC) accuracy

We downloaded the official daily public-domain FCC protected service contour
file ([TV_service_contour_current.zip](https://transition.fcc.gov/bureaus/mb/databases/map/TV_service_contour_current.zip),
47 CFR § 73.619(c)(1), 360 azimuth radials per transmitter; REST demo at
[geo.fcc.gov/api/contours/tv/facilityid/74195.json](https://geo.fcc.gov/api/contours/tv/facilityid/74195.json))
and ran point-in-polygon against all **33,791 US ZCTAs**:

- **96.2%** of US ZCTAs (32,512 / 33,791) lie inside at least one `DTV`/`DCA`
  FCC NLSC contour.
- **68.8%** (23,261 / 33,791) already have **all Big-4 networks** inside their
  enclosing NLSC contours.
- Median `DTV`/`DCA` stations per ZCTA inside NLSC: **10** (P90 = 24, Max = 44).
- For **`49036`**, point-in-polygon immediately returned **8 enclosing
  contours**: `WWMT` (CBS 3), `WOOD-TV` (NBC 8), `WOTV` (ABC 41), `WGVK` (PBS
  52) — all `Grand Rapids-Kalmzoo-B.Crk` — plus `WILX-TV` (NBC 10) and `WSYM-TV`
  (FOX 47) from `Lansing`, and `WINM` from `Ft. Wayne`.
- **Two important FCC LMS quirks verified in the data**:
  1. `facility.dat`'s column `nielsen_dma_rank` actually holds the **market name
     string** (e.g. `Grand Rapids-Kalmzoo-B.Crk`, `Lansing`, `Ft. Wayne`,
     `South Bend-Elkhart`) and is populated for **1,771 / 1,780 (99.5%)** of
     active full-power `DTV` stations; `tv_virtual_channel` is populated for
     **1,761 / 1,780 (98.9%)**, and `network_affiliation` (free-text, needs
     normalization) for **1,771 / 1,780 (99.5%)**.
  2. Digital Replacement Translators (`DRT`, such as `WXMI`'s Battle Creek site
     at 27.2 mi from `49036`) appear as additional contour rows with separate
     `lms_application_id`s joined via `application_facility.dat`, not only
     `facility.dat`'s `license_filing_id`. And key commercial affiliates in
     mid-size markets can be low-power digital (`LPD`), such as South Bend's
     `WBND-LD` (ABC 57) and `WCWW-LD` (CW 25) — so the station table must
     include **`DTV`, `DTS`, `DCA`, and network-affiliated `LPD`** stations,
     not `DTV` alone.

#### Recommended 4-step offline resolution algorithm & user-selectable scope

1. **Resolve ZIP → `(lat, lon, county_fips, state)`**:
   - Lookup in bundled Census 2025 ZCTA Gazetteer (`33,791` ZCTAs,
     [2025_Gaz_zcta_national.zip](https://www2.census.gov/geo/docs/maps-data/data/gazetteer/2025_Gazetteer/2025_Gaz_zcta_national.zip))
     + 2020 ZCTA-to-County ([tab20_zcta520_county20_natl.txt](https://www2.census.gov/geo/docs/maps-data/data/rel2020/zcta520/tab20_zcta520_county20_natl.txt)),
     falling back to **GeoNames `US.txt`** ([download.geonames.org/export/zip/US.zip](https://download.geonames.org/export/zip/US.zip),
     CC BY 4.0) which covers **41,488 US postal codes** including **7,846
     non-ZCTA PO Box and unique ZIPs** (e.g. `10008`). Note: HUD's USPS
     Crosswalk ([huduser.gov/portal/datasets/usps_crosswalk.html](https://www.huduser.gov/portal/datasets/usps_crosswalk.html))
     improves multi-county weighting via `RES_RATIO` but also omits PO-Box-only
     ZIPs; SimpleMaps Pro ($99) covers 41,545 ZIPs with type flags if needed
     later.
2. **Score candidate markets**:
   - Find all stations whose simplified 36-vertex FCC NLSC polygon encloses
     `(lat, lon)`. Group them by canonicalized FCC market string
     (`nielsen_dma_rank`).
   - Pick the **Primary Market** with the highest weighted score (enclosing
     Big-4/PBS contour hits, breaking ties by median transmitter distance to
     `(lat, lon)`). For `49036`, `Grand Rapids-Kalmzoo-B.Crk` wins (`4`
     enclosing DTV contours vs Lansing `2`, Fort Wayne `1`).
   - Include the **full primary market's major stations** (ABC, CBS, NBC, FOX,
     CW, PBS, MyNetworkTV, ION, Univision, Telemundo, UniMás) so providers
     carrying flagship `WZZM` or `WGVU` always match even when the ZIP sits on
     the southern edge of the DMA.
3. **Expose simple, honest user scopes**:
   - **Local market (default)**: Primary market + any **adaptive rural
     fallback** (if the ZIP is outside all NLSC contours or the primary market
     lacks any Big-4/PBS network, expand by Haversine distance 65 → 100 → 200 →
     nearest until each missing network has at least one candidate).
   - **Nearby markets / Radius (e.g. 65 mi or 75 mi, cross-state allowed)**:
     Primary market **plus** all full-power/Class-A/network-`LPD` stations
     within the chosen radius (or adjacent enclosing markets). For `49036` at
     65 mi, this cleanly adds Lansing, Fort Wayne, and South Bend without
     adding Detroit or the Upper Peninsula.
   - **Whole state (optional)**: All stations licensed to the ZIP's state,
     explicitly labelled as state-wide (noting it excludes out-of-state border
     stations).
4. **Total bundled offline footprint** (measured with gzip level 9):
   - US ZIP table (Census ZCTA + GeoNames non-ZCTA overlay): **~390 KB**
   - Active FCC TV stations (`3,135` `DTV`/`DTS`/`DCA`/`LPD` rows): **82.2 KB**
   - Simplified 36-vertex FCC NLSC polygons (`2,788` `DTV`/`DCA`/`DRT` rows):
     **541.8 KB**
   - **Total: ~1.01 MB gzipped**, refreshed at build/release time from public
     federal dumps + GeoNames.
   - **Lightweight FCC build shortcut** (learned from `r0shi/adfall/scripts/build_data.py`,
     live-verified on MI): instead of downloading the 444 MB `tv-study-custom.zip`,
     build scripts can query FCC's pipe-delimited TV Query endpoint per state
     (`https://transition.fcc.gov/fcc-bin/tvq?state=MI&serv=DTV&vac=3&list=4&size=9`),
     which returns `callsign`, `service`, `RF`, `virtual_channel`, `lat/lon`,
     `ERP`, `HAAT`, `facility_id`, and `lms_application_id` ready to join onto
     `TV_service_contour_current.zip` (note: FCC's Akamai edge rejects Python
     `urllib`'s TLS fingerprint with HTTP 403 on OPIF/transition endpoints but
     accepts `curl` / standard browser TLS fingerprints under the public FCC
     Developer API ToS).

---

## 2. IP geolocation as an optional default

### 2.1 Primary-source options compared

| Option | Primary docs | Postal / ZIP? | Cost & plan | Privacy & ops caveats |
| --- | --- | --- | --- | --- |
| **Cloudflare Managed Transforms** ("Add visitor location headers") | [developers.cloudflare.com/rules/transform/managed-transforms/reference](https://developers.cloudflare.com/rules/transform/managed-transforms/reference/) | **Yes**: **`cf-postal-code`** (note spelling — *not* `CF-IPPostalCode`), plus `cf-iplatitude`, `cf-iplongitude`, `cf-ipcity`, `cf-region`, `cf-region-code`, `cf-metro-code`, `cf-ipcountry` | **$0 — available on ALL Cloudflare plans including Free**; works over Cloudflare Tunnel (`cloudflared`) | No accuracy SLA; origin must only trust headers when explicitly behind Cloudflare (`VIPTV_TRUST_CF_GEO_HEADERS=true`) |
| **MaxMind GeoLite2 City** | [dev.maxmind.com/geoip/geolite2-free-geolocation-data](https://dev.maxmind.com/geoip/geolite2-free-geolocation-data), [eula](https://www.maxmind.com/en/geolite2/eula) | Yes (with `accuracy_radius`) | Free account + license key required | EULA mandates updating and deleting old DBs within **30 days** of each release; attribution required |
| **DB-IP Lite City** | [db-ip.com/db/download/ip-to-city-lite](https://db-ip.com/db/download/ip-to-city-lite) | **No** (city + lat/lon only; ZIP is paid-only) | Free, CC BY 4.0 | Must reverse-geocode lat/lon to nearest ZCTA; requires public attribution link |
| **IPinfo Lite** | [ipinfo.io/lite](https://ipinfo.io/lite) | **No** (country + ASN only on free Lite tier) | Free unlimited | City/postal require paid Core/Plus/Max; leaks visitor IP to third party |
| **ipapi.co / ip-api.com** | [ipapi.co/pricing](https://ipapi.co/pricing/), [ip-api.com/docs/legal](https://ip-api.com/docs/legal) | Yes | Free tiers: `ipapi.co` 100/day ("testing/dev, not production"); `ip-api.com` 45/min (**HTTP only, non-commercial only**) | Leaks visitor IP to third party; unsuitable for production HTTPS servers |

### 2.2 Why IP geolocation must only be an editable default

- Per MaxMind's own [US GeoIP2 Accuracy Comparison](https://www.maxmind.com/en/geoip2-accuracy-comparison):
  only **~15%** of US IP lookups resolve to the exact postal code, **~78%**
  return a *different* postal code, and **~32–34%** of city lookups miss even a
  50 km (~31 mi) radius.
- In rural areas like `49036` (Coldwater, MI), regional ISP aggregation PoPs,
  CGNAT, cellular/FWA, and Starlink gateways routinely place a user **30–150+
  miles away** — across DMA borders into Kalamazoo, Lansing, Fort Wayne,
  Detroit, or Chicago.
- **Backend security note**: `backend/server/src/` currently parses **zero**
  forwarded IP or Cloudflare headers (`routes.rs`, `auth/middleware.rs:176-226`,
  `main.rs:121`), and `auth/tests.rs:851-875` explicitly forbids trusting
  `x-forwarded-host`. Adding IP-suggested ZIP lookup must:
  1. Never reuse geo headers for auth, origin pinning, or rate limiting.
  2. Gate header reading on an explicit config flag (`VIPTV_TRUST_CF_GEO_HEADERS`)
     for deployments behind Cloudflare Tunnel (VIPTV's production topology in
     `ops/VPS_COMMUNITY.md`).
  3. Expose a read-only hint endpoint (e.g. `GET /api/iptv/live/locals/detect`
     returning `{ "zip": "49036", "city": "Coldwater", "state": "MI",
     "source": "ip_hint" }`) that merely pre-populates the ZIP field for the
     user to confirm or overwrite.

---

## 3. Exact affiliate call-sign matching (real provider benchmark)

### 3.1 Measured gap in current VIPTV code across 10 real catalogs

We benchmarked `live/crates/live-match/src/callsign.rs` against a
broadcast-context-aware exact FCC call-sign extractor (validated against the
3,143 active K/W base call signs in FCC LMS `facility.dat`) across 6 local VIPTV
provider snapshots (`Installed A–F`) and the 4 newly evaluated Xtream candidate
accounts (`Candidate 1–4`, 173,537 total live streams):

| Anonymized catalog | Total live streams | Current `live-match` (`callsign.rs`) | Proposed FCC exact call sign | Distinct FCC stations | Local streams w/ empty provider EPG | Covered in `epgshare01/US_LOCALS1` | Corrupted provider `epg_channel_id` (wrong call sign) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Candidate 1 | 7,268 | 7 | **257** | 212 | 4 (1.6%) | **257 / 257 (100.0%)** | 7 (2.7%) |
| Candidate 2 | 20,611 | 13 | **909** | **785** | **909 (100.0%)** | **906 / 909 (99.7%)** | 0 |
| Candidate 3 | 8,711 | 119 | 119 | 118 | **119 (100.0%)** | **119 / 119 (100.0%)** | 0 |
| Candidate 4 *(same catalog as 2)* | 20,611 | 13 | **909** | **785** | **909 (100.0%)** | **906 / 909 (99.7%)** | 0 |
| Installed A | 7,120 | 7 | **255** | 211 | 4 (1.6%) | **255 / 255 (100.0%)** | 7 (2.7%) |
| Installed B | 33,249 | 76 | **1,464** | **1,165** | 52 (3.6%) | **1,454 / 1,464 (99.3%)** | 20 (1.4%) |
| Installed C | 20,558 | 374 | **899** | **784** | **462 (51.4%)** | **897 / 899 (99.8%)** | **100 (11.1%)** |
| Installed D | 7,125 | 757 | 775 | 708 | 81 (10.5%) | **775 / 775 (100.0%)** | 13 (1.7%) |
| Installed E *(older snapshot of B)* | 32,594 | 76 | **1,462** | **1,163** | 50 (3.4%) | **1,452 / 1,462 (99.3%)** | 20 (1.4%) |
| Installed F | 3,330 | 392 | 401 | 387 | 119 (29.7%) | **401 / 401 (100.0%)** | 1 (0.2%) |

### 3.2 Five concrete pitfalls proved by the data

1. **Current regexes miss 58%–98.6% of real local streams.** `callsign.rs`
   only matches `NETWORK - CALLSIGN` (`0.2%` of hits!) or `(CALLSIGN)`
   (`23.1%`). Across all 7,450 matched local streams:
   - **60.4%** (`4,498`) use bare trailing or pre-channel call signs with no
     dash or parens (`MI | Kalamazoo | CBS 3 WWMT`, `CBS: MI KALAMAZOO WWMT`,
     `MI | JACKSON | WLNS 6`).
   - **23.1%** (`1,719`) use parenthesized call signs (`Michigan, Kalamazoo CBS (WWMT)`).
   - **9.5%** (`705`) place a bare call sign mid-string (`USA: ABC WOTV BATTLE CREEK`,
     `USA: FOX WXMI GRAND RAPIDS`).
   - **6.9%** (`516`) omit the call sign from the stream name entirely and carry
     it only inside `epg_channel_id` (`US: FOX 2 DETROIT` with `foxwjbk.us`).
   - **0.2%** (`12`) use `NETWORK - CALLSIGN`.
2. **13 real FCC TV stations are trapped in `matcher.rs`'s `CALLSIGN_DENYLIST`
   (`backend/server/src/engine_v3/live/matcher.rs:159-174`).** Denylisting
   English words breaks matching for **`WOOD`** (Grand Rapids NBC 8 — `49036`'s
   own NBC station!), **`WISE`** (Fort Wayne CW 33), **`KING`** (Seattle NBC 5),
   **`WAVE`** (Louisville NBC 3), **`WHO`** (Des Moines NBC 13), **`WEEK`**
   (Peoria NBC/ABC/CW), **`WISH`** (Indianapolis CW 8), **`WOLF`** (Scranton
   FOX 56), **`WILL`** (Urbana PBS 12), `KEEN`, `WIRE`, `WELL`, `WRAP`.
   Conversely, an unguarded `\bWOOD\b` regex false-positives on `24/7 Thieves Of
   The Wood`, `Woody Wood pecker`, and `Boreham Wood vs Sutton`.
   - **Fix**: Never blanket-denylist valid FCC call signs. Instead, require
     **broadcast context corroboration** for English-word call signs (US/local
     broadcast category OR parenthesized `(WOOD)` OR `-DT`/`-TV` suffix, exact
     uppercase token in name, while excluding `24/7`, `PPV`, `VOD`, event slots,
     and sports-team mirror groups like `USA | NFL Teams`). Also preserve all
     **21 active 3-letter `DTV`/`DCA` call signs** (`KGO`, `KGW`, `KHQ`, `KOB`,
     `KSL`, `KYW`, `WBZ`, `WGN`, `WHA`, `WHO`, `WHP`, `WIS`, `WJW`, `WJZ`,
     `WLS`, `WMC`, `WOI`, `WRC`, `WSB`, `WWJ`, `WWL`).
3. **Provider city/state labels are frequently wrong — exact FCC call sign wins.**
   Real providers mislabeled `WILX` (Onondaga, **MI**) as `NY | Onondaga | NBC 10 WILX`
   (confusing Onondaga, MI with Onondaga County, NY) and labeled Grand Rapids
   PBS `WGVU` as both `IN | SOUTH BEND | WGVU` and `MI | WGVU PBS Detroit`.
   Matching strictly by FCC call sign recovers these streams accurately.
4. **Multicast dual-affiliate subchannels (172 distinct FCC stations across the
   dataset!).** A single FCC call sign routinely broadcasts multiple major
   networks on `.1`, `.2`, `.3` subchannels — e.g., around `49036`:
   - `WPTA` (Fort Wayne): `.1` **ABC** and `.2` **NBC** (one provider labels both
     bare `WPTA` in separate `USA | ABC` and `USA | NBC` categories!)
   - `WSBT` (South Bend): `.1` **CBS** and `.2` **FOX** (`WSBT-DT2`, but provider
     stamped `epg_channel_id = wsbt.us` — CBS's `.1` guide!)
   - `WOTV` (Battle Creek): `.1` **ABC** and `.2` **CW** (`WOTV-D2` — note `-D2`
     abbreviation!)
   - `WGVU` (Grand Rapids): `.1` **PBS** and `.2` **PBS Kids** (both stamped
     `wgvu.us`!)
   - **Rule**: Local channel identity must be keyed by **`(base_call_sign,
     subchannel_or_network)`**, NOT `base_call_sign` alone! Reuse
     `matcher::network_conflicts()` (`matcher.rs:938-981`) so an ABC stream and
     an NBC/CW/FOX stream sharing one call sign never merge into one channel or
     borrow each other's EPG.
5. **Corrupted provider `epg_channel_id`s are common (up to 11.1% on one
   provider).** Observed examples include Grand Rapids FOX `WXMI` mapped to
   Cedar Rapids `foxkfxa.us`, Cleveland PBS `WVIZ` mapped to Cleveland ABC
   `abcwews.us`, Miami FOX `WSVN` mapped to York PA `fox43wpmt.us`, Memphis ABC
   `WATN` mapped to NYC `abcwabc.us`, and Sacramento CBS 13 mapped to
   `US: TEENNICK`.
   - **Rule**: When a stream's **name** carries an unambiguous FCC call sign and
     its `epg_channel_id` embeds a *different* FCC call sign (or non-local
     station ID), **ignore the conflicting provider EPG ID** and fill from the
     verified local guide by exact `(call_sign, subchannel/network)`.

---

## 4. Official & public TV guide (EPG) APIs and websites

There is **no free, official, public REST API** for US local broadcast affiliate
schedules. Because US local stations independently schedule local news,
syndicated programming (*Jeopardy!*, *Wheel of Fortune*), sports preemptions,
and multicast subchannels, accurate ZIP-to-lineup and call-sign guide data is a
commercial metadata market.

### 4.1 Official & licensed APIs

| Source | Primary URL | ZIP→Lineup & Call-sign + `.2`/`.3`? | Pricing & licensing | Multi-user VIPTV viability |
| --- | --- | --- | --- | --- |
| **TV Media API v4** *(Univerus Media Inc.)* | [developer.tvmedia.ca](https://developer.tvmedia.ca/) | **Yes** (`GET /tv/v4/lineups?postalCode={ZIP}`, `/lineups/{id}`, `/listings/grid`, up to 14 days, FCC call signs + `.1`/`.2`/`.3`) | Quote-based commercial plans by call volume & seats | **Best licensed B2B option** for an indie/SMB multi-user app without Gracenote enterprise floors |
| **XMLTVListings** *(TV Media consumer sibling)* | [xmltvlistings.com/help/api](https://www.xmltvlistings.com/help/api) | **Yes** (OTA/cable by ZIP, call signs + subchannels, 14 days XMLTV) | **~$20/yr** (max 5 lineups, 5 downloads/day) | **BYOK only** — ToS strictly bans redistribution or shared multi-user backend use |
| **Schedules Direct** *(JSON API `20141201`)* | [schedulesdirect.org](https://www.schedulesdirect.org/), [API-20141201](https://github.com/SchedulesDirect/JSON-Service/wiki/API-20141201) | **Yes** (Gracenote data: `GET /headends?country=USA&postalcode=49036`, `atscMajor`/`atscMinor`, 14+ days) | **$35/yr per household** (max 4 lineups) | **BYOK only & strict eligibility**: **zero shared accounts**; requires approved non-commercial/FOSS app registration (**Emby blacklisted June 1, 2021** upon closing source/commercializing) |
| **Gracenote (Nielsen) On API** | [developer.tmsapi.com](https://developer.tmsapi.com/), [gracenote.com](https://www.gracenote.com/) | **Yes** (industry gold standard: `tmsId`, OTA ZIP lineups, subchannels, artwork) | Custom enterprise B2B only (multi-thousand-dollar/yr floor + per-subscriber royalties) | Enterprise only (how Plex Pass, Emby Premiere, Channels DVR $8/mo fund it) |
| **TitanTV / MediaStar** | [titantv.com](https://www.titantv.com/), [titantvinc.com](https://www.titantvinc.com/) | **Yes** (NAB-affiliated; stations publish authoritative PSIP schedules via MediaStar) | Bespoke B2B contracts only; no public API; website ToS bans scraping | Enterprise B2B only |
| **TiVo (Xperi) / Red Bee / FYI TV** | [tivo.com](https://www.tivo.com/), [redbeemedia.com](https://www.redbeemedia.com/) | Yes (14-day linear/OTA) | Enterprise B2B quote-only | Enterprise B2B only |
| **PBS TVSS API** | [docs.pbs.org/docs/tvss-api/overview](https://docs.pbs.org/docs/tvss-api/overview/) | PBS stations only (Gracenote-backed) | Restricted to PBS member stations & approved partners (`X-PBSAUTH`) | Not open to third-party apps *(public `localization.services.pbs.org/localize/zipcode/{zip}/` only returns flagship station call signs, not schedules)* |
| **ABC / CBS / NBC / FOX / CW** | Station sites | No official public local schedule API | N/A | Affiliates independently embed TitanTV/Gracenote/TVPassport web widgets |
| **TVMaze / TMDB / TheTVDB** | [tvmaze.com/api](https://www.tvmaze.com/api) | **No** (national premiere airings only) | Free / low-cost | **Unusable for local EPG**: no local news, syndication, time-zone delays, preemptions, or `.2`/`.3` subchannels |

### 4.2 Public websites & community XMLTV aggregators (live-verified)

| Source | Primary URL / status | Live test & primary-source reality (2027-01-01) | Legal / reliability verdict |
| --- | --- | --- | --- |
| **`epgshare01/US_LOCALS1`** *(already in VIPTV!)* | [epgshare01.online/epgshare01](https://epgshare01.online/epgshare01/) | **Live & working.** 4,471 channels, **100% scheduled** (~48h window, daily rebuild). Covers **2,684 distinct US call signs**, **40/40 (100%)** stations around `49036`, and **99.3%–100.0%** of matched FCC streams across all 10 tested catalogs. **Gap**: only **107 / 2,886 (3.7%)** entries are `.2`+ subchannels (includes `WSBT-DT2` & `WPTA-DT2`, lacks `WOTV-DT2` & `WGVU-DT2`). | **Best zero-config default today** (already wired in `backend/server/src/provider/public_guide.rs:6-12`), but single-maintainer bus factor + no commercial SLA. Keep cached last-good guide & pair with BYOK. |
| **Zap2it / Gracenote Web Grid** (`jef/zap2xml`, `GraceNoteScraper`) | `tvlistings.gracenote.com` | **Still works live ONLY with `aid=orbebb` (fragile).** Nexstar shut down Zap2it on March 25, 2025, and Gracenote killed legacy tags (`aid=gapzap`, `lat`, `chi`) in July 2025 (our probe with `aid=gapzap` returned HTTP 400). However, **using `jef/zap2xml`'s exact `aid=orbebb` + `device=X` params** plus `gapzap_webapi/api/Providers/getPostalCodeProviders/USA/{ZIP}/gapzap/en` (from `daniel-widrick/GraceNoteScraper`, eliminating `zap2xml`'s broken `tvtv.us` wiki step) **returned HTTP 200 live on 2027-01-01**: `49036` OTA = **89 channels** (full `.1`–`.9` subchannels), `USA-DITV563-DEFAULT` = **627 channels**, `USA-MI21431-DEFAULT` = **590 channels**, `10008` PO Box = **127 channels**. **Gaps & fragility**: `49036` OTA misses `WXMI`, `WZZM`, `WGVU`, and South Bend (only `DITV563` has all DMA 563 flagships); `89049` NV returned 9 diginet channels (0 Big-4); `99723` AK returned HTTP 400; `zap2it.tmsimg.com` DNS died Feb 2026 (switched to `zpmc.tmsimg.com`/`dshm.tmsimg.com`); parallel fetches >72h hit rate limits (`jef/zap2xml#95`); datacenter IPs face Cloudflare blocks. | **Good as a self-hosted BYO XMLTV sidecar** (`GraceNoteScraper` / `zap2xml`), **too fragile & ToS-violating** to bake in as VIPTV's sole central backend source. |
| **TitanTV internal JSON** (`kmitchel/titantv-grabber`) | `titantv.com/api` | **Works only with a personal TitanTV account UUID.** Uses `/api/lineup/{user_uuid}`, `/api/channel/{user_uuid}/{lineup_uuid}`, `/api/schedule/{user_uuid}/{lineup_uuid}/{YYYYMMDDHHMM}/{mins}` in 6h chunks (7 days). Unauthenticated requests return HTTP 400/404. | **Personal BYO grabber only** — requires user-copied browser DevTools UUIDs and violates TitanTV ToS for automated redistribution. |
| **`acidjesuz/EPGTalk`** (`US_local_guide.xml.gz`) | [github.com/acidjesuz/EPGTalk](https://github.com/acidjesuz/EPGTalk) | **Live & updated every 6h**, 2.2 MB gzipped. Direct parse measured **only 291 US local channels** (vs `epgshare01/US_LOCALS1`'s 4,471), using `I4.1.43312.gracenote.com` IDs with city names (`CBS El Paso`) and **zero FCC call signs**, covering **0/22** of `49036`'s regional stations. | Not suitable for call-sign local matching (much narrower than `epgshare01/US_LOCALS1`). |
| **`vcicio/US-EPG`** & **`dropy2008/usa-locals`** | [github.com/vcicio/US-EPG](https://github.com/vcicio/US-EPG), [github.com/dropy2008/usa-locals](https://github.com/dropy2008/usa-locals) | `vcicio/US-EPG` repackages `epgshare01` (`US_LOCALS1`/`US2`/`US_SPORTS1`) into per-state 3-day `.xml.gz` files on GitHub Pages (same single upstream dependency). `dropy2008/usa-locals` lists 849 Big-4 affiliates but is stale since Oct 2025. | Useful only as BYO XMLTV mirrors; no independent upstream beyond `epgshare01`. |
| **TVTV.us** | `tvtv.us` | **Blocked / broken.** Migrated from `/api/v1/` JSON to HTMX + Cloudflare; our live probe got **HTTP 403** on HTML and **HTTP 404** on `/api/v1/lineup/.../channels`; `iptv-org/epg`'s own config notes HTTP `429` rate limits. | **Do not depend on.** |
| **TVPassport** | [tvpassport.com/terms-of-service](https://www.tvpassport.com/terms-of-service) | Operated by TV Media Inc.; `iptv-org/epg` scrapes station pages, breaking on DOM/WAF changes. | ToS explicitly bans scraping/caching; use licensed **TV Media API v4** or **BYOK XMLTVListings** instead. |
| **TVGuide.com** | [fandom.com/terms-of-use](https://www.fandom.com/terms-of-use) | Uses internal `backend.tvguide.com` key + Cloudflare Bot Management / Turnstile + heavy `403`/`429` limits. | **Do not depend on.** Bans scraping in Fandom ToS. |
| **OnTVTonight** | `ontvtonight.com` | `iptv-org/epg` grabber literally imports `@ntlab/awswaf` (AWS WAF anti-bot challenge). | **Do not depend on.** |
| **`iptv-org/epg`** | [github.com/iptv-org/epg](https://github.com/iptv-org/epg) | Node grabber scripts (no hosted XMLTV). High breakage from WAFs/IP blocks; `titantv.com` grabber removed. | Fragile maintenance burden + upstream ToS violations. |
| **Open-EPG / EPG.pw / EPG.best / IPTVBoss** | [open-epg.com](https://open-epg.com/), [epg.pw](https://epg.pw/) | Community/grey-area XMLTV hosts (`xmltv.net` is Australia-only; `open-epg.com`'s legacy `unitedstates1.xml.gz` path returned HTTP 404). | Acceptable only as **user-supplied BYO XMLTV URLs**, never baked-in commercial dependencies. |

### 4.3 GitHub open-source EPG & local-station ecosystem findings

Direct inspection of active 2025–2027 GitHub repositories confirmed what works in
practice and what tools VIPTV can interoperate with (or borrow patterns from):

| Repo | Stack / status | What it contributes to VIPTV's design |
| --- | --- | --- |
| [jef/zap2xml](https://github.com/jef/zap2xml) & [jesmannstl/zap2xml](https://github.com/jesmannstl/zap2xml) | TypeScript/Node (MIT, active 2026) | Proved `tvlistings.gracenote.com/api/grid` still responds with `aid=orbebb`, `device=X`, `lineupId=USA-lineupId-DEFAULT`, `headendId=lineupId`, and `zpmc.tmsimg.com`/`dshm.tmsimg.com` artwork. Caveats: `jef/zap2xml`'s `Retrieving-Lineup-ID` wiki points to `tvtv.us` (now Cloudflare-blocked), and `Promise.all` across 6h chunks hits rate limits past ~72h (`#95`). |
| [daniel-widrick/GraceNoteScraper](https://github.com/daniel-widrick/GraceNoteScraper) | Go (`v0.6.0`, Dec 2026) | Cleanest standalone Gracenote XMLTV sidecar: discovers all OTA/cable/satellite lineups directly via `getPostalCodeProviders/USA/{ZIP}/gapzap/en` (no `tvtv.us` needed), probes channels with `timespan=1`, fetches 14 days sequentially with retry backoff + on-disk grid cache, handles inconsistent Gracenote JSON scalar types (`FlexString`/`FlexBool`), and enriches icons from `tv-logo/tv-logos`. |
| [th0ma7/gracenote2epg](https://github.com/th0ma7/gracenote2epg) & [edit4ever/script.module.zap2epg](https://github.com/edit4ever/script.module.zap2epg) | Python 3 (active 2025–2026) | Smart refresh pattern: re-fetches only the next 48–72h live while caching days 3–14 locally to stay under Gracenote velocity limits. |
| [sunsettrack4/script.service.easyepg-lite](https://github.com/sunsettrack4/script.service.easyepg-lite) | Python (pushed Dec 2026) | Reference for BYOK official Gracenote TMS API (`data.tmsapi.com/v1.1/stations/.../airings?api_key=...`) plus `tvtv.us/partial/source/...` HTMX endpoints. |
| [kmitchel/titantv-grabber](https://github.com/kmitchel/titantv-grabber) | Python (Nov 2026) | Shows TitanTV's internal `/api/lineup/{user_uuid}` + `/api/channel` + `/api/schedule` JSON API (requires a user's logged-in browser UUID; personal BYO grabber only). |
| [toorone/EPGarr](https://github.com/toorone/EPGarr) | Rust | Reference Rust client (`reqwest` + `serde_json`) for Schedules Direct `json.schedulesdirect.org/20141201/` (no standalone crates.io crate exists). |
| [r0shi/adfall](https://github.com/r0shi/adfall) | Python (MIT, Dec 2026) | Validates FCC NLSC contour ("airshed") lookup and documents FCC's lightweight pipe-delimited `tvq` per-state export + Akamai `curl` TLS workaround for `publicfiles.fcc.gov`. |
| [jesmannstl/tvlogos](https://github.com/jesmannstl/tvlogos), [tv-logo/tv-logos](https://github.com/tv-logo/tv-logos), [Jasmeet181/mediaportal-us-logos](https://github.com/Jasmeet181/mediaportal-us-logos) | Static PNG/SVG assets | Call-sign-keyed US affiliate logos (`WWMT`, `WOOD`, `WLS`, etc.) usable through VIPTV's backend image proxy (`live/docs/research/logos-metadata.md`). |
| [Dispatcharr/Dispatcharr](https://github.com/Dispatcharr/Dispatcharr), [m3ue/m3u-editor](https://github.com/m3ue/m3u-editor), [Pharaoh-Labs/channelidentifiarr](https://github.com/Pharaoh-Labs/channelidentifiarr) | Active 2026 IPTV managers | Converge on the same practical pattern: BYO XMLTV URL + BYOK Schedules Direct + call-sign (`-DT`) auto-matching + optional user-installed plugins (`jesmannstl/zap2xml_dispatcharr_plugin`). |

**Live Gracenote lineup comparison for `49036` (`aid=orbebb`, 2027-01-01):**

| Gracenote lineup (`49036`) | Total channels | `49036` regional stations (of 24) | Key stations included | Key stations missing |
| --- | ---: | ---: | --- | --- |
| `USA-lineupId-DEFAULT` (OTA) | 89 | **14 / 24** | `WWMT`, `WOOD`, `WOTV` (+`.2` CW), `WGVK`, `WZPX`, `WLLA`, Lansing (`WLNS`, `WILX`, `WLAJ` +`.2` CW, `WSYM`), Fort Wayne (`WANE`, `WPTA` +`.2` NBC, `WFFT`, `WISE`) — **all `.1`–`.9` subchannels** | `WXMI` (FOX 17!), `WZZM` (ABC 13), `WGVU` (PBS 35), `WKAR`, South Bend |
| `USA-DITV563-DEFAULT` (DIRECTV DMA 563) | 627 | 8 / 24 | **100% of DMA 563 flagships**: `WWMT` (3), `WOOD` (8), `WZZM` (13), `WXMI` (17), `WGVU` (35), `WOTV` (41 + 42 CW), `WZPX` (43), `WLLA` (64) | All Lansing, Fort Wayne, South Bend |
| `USA-MI21431-DEFAULT` (Charter Coldwater) | 590 | 8 / 24 | `WWMT`, `WOOD`, `WOTV` (+`.2` CW), `WXMI`, `WZPX`, `WLLA`, `WILX` (Lansing NBC), `WKAR` (East Lansing PBS + PBS Kids) | `WZZM`, `WGVU`, `WLNS`, `WLAJ`, `WSYM`, Fort Wayne, South Bend |

This independently confirms our geographic finding: **OTA-only lineups miss key home-DMA flagships (`WXMI`, `WZZM`, `WGVU`) and fail in ultra-remote ZIPs (`89049` NV, `99723` AK)**, which is why VIPTV's offline FCC NLSC + primary-market expansion + nearby-radius model is strictly more reliable for deciding *which* local stations belong to a ZIP.

### 4.4 How peer self-hosted media servers solve this

- **Jellyfin** ([jellyfin.org/docs/general/server/live-tv](https://jellyfin.org/docs/general/server/live-tv/)): $0 FOSS — user brings **BYOK Schedules Direct** (approved FOSS client) or **BYO XMLTV URL**.
- **Emby** ([emby.media/premiere.html](https://emby.media/premiere.html)): Blacklisted by Schedules Direct on June 1, 2021 after commercializing; bundles **Gracenote** via paid **Emby Premiere** ($4.99/mo, $54/yr).
- **Plex** ([plex.tv/plex-pass](https://www.plex.tv/plex-pass/)): Bundles **Gracenote** via paid **Plex Pass** ($6.99/mo, $69.99/yr).
- **Channels DVR** ([getchannels.com/dvr-server](https://getchannels.com/dvr-server/)): Recurring-only **$8/mo** ($80/yr) specifically to sustain commercial **Gracenote** guide licensing.
- **Dispatcharr** ([github.com/Dispatcharr/Dispatcharr](https://github.com/Dispatcharr/Dispatcharr)): Ingests user-supplied **Schedules Direct** or **XMLTV URLs**, normalizes channel-to-guide matching, and exports unified XMLTV.
- **HDHomeRun (SiliconDust)** ([github.com/Silicondust/documentation](https://github.com/Silicondust/documentation)): Official Gracenote XMLTV (`api.hdhomerun.com/api/xmltv`) gated to owned HDHomeRun hardware (`DeviceAuth`; 3d free / 14d with $35/yr DVR).

### 4.5 Recommended zero-config, free-by-default guide strategy for VIPTV

Requirement: **completely free and working by default — no user API keys,
subscriptions, or manual XMLTV setup required.**

1. **Tier 1 — Provider schedule (call-sign verified)**:
   - Use the provider's own `provider_schedule_v1` / `live_source_schedule_v1`
     when it has programmes in the window **and** its `epg_channel_id` does not
     embed a *different* FCC call sign or wrong subchannel (`WXMI` vs `KFXA`,
     `WSBT-DT2` vs `WSBT-DT1`). Never overwrite a user's manual `pinned_epg_id`
     / `live_epg_pins`.
2. **Tier 2 — `epgshare01/US_LOCALS1` (zero-config default, already in VIPTV)**:
   - Already fetched daily by `backend/server/src/provider/public_guide.rs:6-12`
     with conditional HTTP requests (`ETag`/`Last-Modified`) and last-good
     caching.
   - Upgrading `live-match/src/callsign.rs` to match bare trailing/inline call
     signs + FCC validation immediately gives **99.3%–100.0%** primary-station
     coverage across every tested provider and **40/40 (100%)** around `49036`
     with **zero extra network calls**.
3. **Tier 3 — Rate-limited, cached Gracenote widget fallback (free, zero user setup)**:
   - Only invoked on the backend for local stations or `.2`/`.3` subchannels
     that **both** Tier 1 and Tier 2 miss (e.g., `WOTV-DT2` CW, `WGVU-DT2` PBS
     Kids, or if `epgshare01` has a temporary outage).
   - Uses `getPostalCodeProviders/USA/{ZIP}/gapzap/en` → `api/grid` (OTA +
     DMA DIRECTV lineup), fetching **24–48h sequentially** in 6h chunks with
     backoff (the `GraceNoteScraper` pattern, never `Promise.all`), **cached
     12–24h per lineup** in SQLite so one fetch serves every user in that
     market, and keeping `aid` (`orbebb`) runtime-configurable via env var
     (e.g., `VIPTV_GRACENOTE_AID`) so an affiliate-code rotation never requires
     a code deploy.
   - **Graceful degradation**: Because this is an unofficial endpoint subject to
     Cloudflare/datacenter-IP blocking and ToS risk, failure must be silent and
     non-fatal — VIPTV falls back to last-good cached programmes, Tier 2
     (`epgshare01`), or the standard `"Live"` block without breaking playback or
     the guide.
4. **Reference only (not required from users)**:
   - Supporting an optional advanced **custom XMLTV URL** (for power users who
     already run Dispatcharr/HDHomeRun) or a future server-funded **TV Media API
     v4** commercial license stays strictly optional — never required for local
     channels to work out of the box.

---

## 5. Integrating into VIPTV without rebuilding + optional Rebuild Lineup

### 5.1 Why VIPTV's current schema already fits cleanly

Audit of `backend/server/src/engine_v3/live/` and `app/composeApp/src/commonMain/kotlin/org/viptv/app/features/live/`:

- **`US_Combined.json` leaves numbers `1–100` completely empty** (its 463
  channels span `101–1609`).
- **`lineup::serve_lineup_page()` (`lineup.rs:1333-1474`)** queries
  `live_lineup_channels WHERE account_id=?1 AND (lineup_id=?2 OR lineup_id LIKE 'custom:%') ORDER BY sort_order, channel_number, id`
  and sorts category groups by `(cat_sort, min_ch_num, label)`. Any channel
  stored in category `"Local"` with virtual channel numbers `2–69` (or `1–99`)
  and `sort_order < 0` automatically appears first in the guide without moving
  or renumbering a single existing channel.
- **EPG resolution (`epg_janitor::resolve_borrowed_guide`,
  `epg_janitor.rs:328-427`)** already checks (1) manual pin → (2) backing
  stream guide (`provider::public_guide::stream_guide`, which reads
  `public_guide_match_v2` for `epgshare01/US_LOCALS1`!) → (3) lineup-level
  repair → (4) borrowed `epg_id`. Once `live-match` recognizes bare/inline call
  signs and conflicting provider EPG IDs, local channels inserted into
  `live_lineup_channels` receive `US_LOCALS1` listings automatically!
- **Existing `preserve_existing` caveat (`lineup.rs:965-1063`)**: When
  `preserve_existing = true`, unmatched rows (such as a `"Local"` category not
  in `US_Combined.json`) already survive untouched! However, rebuilt channels
  reset `sort_order` to `0..N`, so saved `"Local"` rows should use negative
  `sort_order` (e.g. `-1000 + channel_number`) so they remain pinned ahead of
  News (`101`, `sort_order = 0`).

### 5.2 Flow A: Non-destructive "Add local channels" (no lineup rebuild)

Mirror the exact safety architecture already shipped in **`gaps.rs` /
`gaps/edits.rs`** (`LIVE-LINEUP-REVIEW-001`):

1. **Entry point**: In `LiveOrganizeScreen.kt` (Rebuild Lineup tab) and
   `TvLiveOrganizeScreen.kt` (Mode & Lineup section), place **Local channels**
   beside **Review missing channels** (enabled whenever an active saved lineup
   exists and the profile has `manage_integrations` write access).
2. **Location & scope controls**:
   - ZIP input (optionally pre-filled via `GET /api/iptv/live/locals/detect` if
     Cloudflare geo headers are enabled and trusted, clearly labelled as a
     suggestion).
   - Scope selector: **Local market** (default) · **Nearby (65 mi)** · **Whole
     state** (plus optional "Include subchannels" toggle when available).
3. **Preview / Review (`POST /api/iptv/live/lineups/locals/preview`)**:
   - Resolves target FCC stations offline, scans the profile's enabled LiveTv
     sources (`provider_live` + active private caches, filtering hidden/adult/
     event/non-linear groups) by exact `(call_sign, subchannel/network)`.
   - Returns grouped stations (call sign, virtual channel, network, city/state,
     market, distance, matched backing streams ranked by health & quality, and
     guide status: `provider_guide` / `public_guide` / `missing`), plus an HMAC
     `revision` token binding the saved lineup fingerprint.
   - Marks already-present local stations as occupied/unchanged and reports
     missing market stations honestly with reasons (e.g. "No matching stream in
     your sources").
4. **Atomic Apply (`POST /api/iptv/live/lineups/locals/apply`) & Undo (`.../undo`)**:
   - Inserts only the selected local channels into `live_lineup_channels`
     (category `"Local"`, `sort_order = -1000 + idx`) and their backing streams
     into `live_lineup_channel_streams` inside an `IMMEDIATE` transaction.
   - **Never modifies, reorders, or drops any existing channel**, favourite,
     stream order, or manual `pinned_epg_id`.
   - Stores a single-batch undo record (mirroring `live_lineup_gap_batch`) and
     triggers `app.providers.refresh_repair_candidates()` / public guide fetch
     for any newly matched `US_LOCALS1` IDs.
   - Optional **"Replace existing locals only"** action (distinct from
     non-destructive add) lets users who move to a new ZIP swap *only*
     `category_name = 'Local'` rows while leaving channels `101–1609` intact.

### 5.3 Flow B: Optional integration inside existing Rebuild Lineup

Extend `LineupMatchRequest` (`lineup.rs:76-85`, `RemoteLiveOrganize.kt`) with an
optional block (default `None` so existing behavior is 100% unchanged):

```json
{
  "lineup_id": "US_Combined",
  "sensitivity": "balanced",
  "preserve_existing": false,
  "local_channels": {
    "enabled": true,
    "zip": "49036",
    "scope": "local_market",
    "radius_miles": 65,
    "include_subchannels": false
  }
}
```

- **Preview (`POST /api/iptv/live/lineups/preview`)**: Prepends a `"Local"`
  entry in `categories` stats and includes matched local affiliates in `samples`
  so users see exact local coverage before committing.
- **Apply (`POST /api/iptv/live/lineups/apply`)**:
  - When `local_channels.enabled == true`: builds the `"Local"` planned channels
    ahead of `US_Combined`'s categories (persisting the chosen ZIP/scope on
    `live_view_settings` so future rebuilds remember it).
  - When `preserve_existing == true` and `local_channels` is omitted/disabled:
    preserves any previously added `"Local"` rows untouched (keeping negative
    `sort_order`).
- **Interaction with `gaps.rs` (`Review missing channels`)**:
  - `gaps.rs:58` checks `preset.channel_count <= 463` (static preset count,
    unaffected) and `gaps/catalog.rs:109` collects `saved.occupied` from all
    saved `US_Combined` rows (`1–99` locals never collide with `101–1609`
    preset gaps).

### 5.4 Pivoting to a global **Automatic** mode (vs extending static presets)

Measuring two installed multi-country catalogs (`33.2k` and `20.6k` channels)
and CC0 [iptv-org/database](https://github.com/iptv-org/database)
`channels.json` (**32,400 channels across 200+ countries**, 80%–98% carrying
genre categories) explains why static presets (`US_Combined.json`, 463 channels)
drop valuable content and don't generalize internationally:

- On the `33.2k` catalog: **7,115 US channels** (1,287 locals + 2,000+ sports
  events + 763 FAST + hundreds of cable/UHD/Spanish channels omitted by
  `US_Combined`), **1,553 UK**, **1,242 Canada** (incl. 98 `Canada | Local`
  stations with `C[A-Z]{3}` call signs), and **401 Mexico/LATAM** (zero Mexico
  preset exists). On the `20.6k` catalog: **4,599 US**, **831 Canada**, **802
  Mexico/LATAM**, **714 UK**.
- VIPTV already fetches **25 countries** from `epgshare01` (`US2`, `US_LOCALS1`,
  `CA2`, `UK1`, `MX1`, `ES1`, `FR1`, `BR1`, `AR1`, `CO1`, `CL1`, `DO1`, `PE1`,
  etc.) + 4 `i.mjh.nz` FAST feeds, already runs `live-events` to separate active
  events from empty slots, and already deduplicates multi-provider streams via
  `combined:` merged-channel routing in `engine_v3/live.rs`.
- Therefore, adding a new **`Automatic` (`mode = "auto"`)** mode driven by a
  **multi-country Location set** (Primary Location with country + optional
  postal/area + optional extra countries) — while leaving existing `Rebuilt
  Lineup` untouched — unlocks global coverage, keeps all real linear channels
  for chosen countries, filters out-of-area US/CA/UK local stations to just the
  user's area, preserves strict XXX/adult filtering, and requires zero hardcoded
  presets.

---

## 6. Measured `49036` coverage across anonymized catalogs

Testing the 23 key Big-6/ION stations across the four markets within ~65 mi of
`49036` (Grand Rapids–Kalamazoo–Battle Creek primary DMA + Lansing + Fort Wayne
+ South Bend–Elkhart):

| Anonymized source | Primary DMA (GR–Kazoo–BC, 8 stn) | Lansing (5 stn) | Fort Wayne (5 stn) | South Bend (5 stn) | Total 49036 regional (of 23) | Provider EPG present? | `US_LOCALS1` fill rate |
| --- | --- | --- | --- | --- | ---: | --- | ---: |
| Installed B | 6 (`WWMT`, `WOOD`, `WOTV`, `WZZM`, `WXMI`, `WGVU`) | **5/5** | 3 (`WANE`, `WPTA`, `WFFT`) | 4 (`WNDU`, `WSBT`, `WBND`, `WCWW`) | **18 / 23** | Mostly yes (some wrong subchannel EPG) | 18 / 18 (100%) |
| Installed C | 6 (`WWMT`, `WOOD`, `WOTV`, `WZZM`, `WXMI`, `WGVU`) | 4/5 (`-WLAJ`) | 3 (`WANE`, `WPTA`, `WFFT`) | 2 (`WNDU`, `WSBT`) | **15 / 23** | Partial + wrong EPG (`WXMI→KFXA`) | 15 / 15 (100%) |
| **Candidate 2 & 4** *(identical catalog)* | 5 (`WWMT`, `WOOD`, `WZZM`, `WXMI`, `WGVU`) | **5/5** | 2 (`WPTA`, `WFFT`) | 4 (`WNDU`, `WSBT`, `WBND`, `WCWW`) | **16 / 23** *(25/40 incl. Toledo & Detroit)* | **0%** (all empty) | **16 / 16 (100%)** |
| Candidate 3 | 0 | 1 (`WLAJ`) | 0 | 0 | **1 / 23** *(6/40 incl. Detroit)* | 0% | 1 / 1 |
| Candidate 1 *(same local pool as Installed A)* | 0 | 0 | 0 | 0 | **0 / 23** *(5/40 Detroit only)* | Mixed (some wrong) | — |

Takeaway: even across large multi-provider setups, **no single provider carries
every nearby low-power/satellite station** (e.g. none carried `WGVK`, `WZPX`,
`WISE`, `WFWA`, or `WNIT`), while combining providers + multi-stream failover in
`live_lineup_channel_streams` reaches **100% of Big-4 + PBS** for `49036`'s
primary DMA (`WWMT`, `WOOD`, `WOTV`/`WZZM`, `WXMI`, `WGVU`) and **100% of
Lansing's Big-5**, with `epgshare01/US_LOCALS1` filling every missing listing.

---

## 7. Open questions for design & product

1. **Channel numbering collisions across adjacent markets**: In **Nearby (65 mi)**
   mode, two markets can share a virtual channel number (e.g., `WWMT` 3, `WLNS`
   6, `WOOD` 8, `WILX` 10, `WZZM` 13, `WANE` 15, `WNDU` 16, `WXMI` 17 — no
   collision in `49036` for primary Big-4, but `WTVG` Toledo 13 collides with
   `WZZM` Grand Rapids 13, and `WOLP-CD` 15 collides with `WANE` 15). Options:
   - Use actual FCC virtual channel (`2–69`) for primary market and allocate
     open slots in `70–99` (or next free slot `< 100`) for colliding adjacent-market
     stations, **or**
   - Always assign compact sequential numbers `1..N` ordered by `(market_tier,
     network_priority, virtual_channel)` while displaying the station's real
     virtual channel in the title (`CBS 3 · WWMT · Kalamazoo, MI`).
2. **Primary-market station caps**: Should **Local market** include only the
   core broadcast networks (`ABC`, `CBS`, `NBC`, `FOX`, `CW`, `PBS`, `MyNet`,
   `ION`, `Univision`, `Telemundo`) by default, or also independent/religious
   full-power stations (e.g. `WLLA`, `WINM`)?
3. **Multicast `.2`/`.3` subchannels**: Should dual-affiliate `.2` feeds that
   carry a **Big-6 network** (like `WPTA-DT2` NBC, `WSBT-DT2` FOX, `WOTV-DT2`
   CW) always be first-class channels (recommended!), while diginet `.2`/`.3`
   subchannels (MeTV, Grit, Bounce — already present as national feeds in
   `US_Combined.json`) stay opt-in?
4. **Gracenote fallback toggle**: Should the server-side Gracenote widget
   fallback (`aid=orbebb`, sequential 6h chunks cached 12–24h per lineup) be
   enabled by default for missing `.2`/`.3` subchannels and `epgshare01` gaps,
   or kept behind a backend env flag (e.g. `VIPTV_GRACENOTE_FALLBACK=true`) so
   the backend relies purely on `epgshare01/US_LOCALS1` unless opted in?
5. **Non-US presets**: `UK_Combined`, `CA_Telus`, etc. exist in
   `lineup_presets.rs`. This research covers **US ZIPs + FCC LMS**; Canadian
   postal codes + ISED broadcast data (`live/docs/research/logos-metadata.md`)
   can plug into the same abstraction as a follow-up.

---

## Primary sources

- US Census Bureau, *2025 Gazetteer Files (ZCTAs)*:
  https://www2.census.gov/geo/docs/maps-data/data/gazetteer/2025_Gazetteer/2025_Gaz_zcta_national.zip
- US Census Bureau, *2020 ZCTA5 to County Relationship File*:
  https://www2.census.gov/geo/docs/maps-data/data/rel2020/zcta520/tab20_zcta520_county20_natl.txt
- US Census Bureau, *ZCTA Methodology*:
  https://www.census.gov/programs-surveys/geography/guidance/geo-areas/zctas.html
- HUD PD&R, *USPS ZIP Code Crosswalk Files & API*:
  https://www.huduser.gov/portal/datasets/usps_crosswalk.html and
  https://www.huduser.gov/portal/dataset/uspszip-api.html
- GeoNames, *US Postal Codes (`US.zip`, CC BY 4.0)*:
  https://download.geonames.org/export/zip/US.zip
- SimpleMaps, *US Zip Codes Database*:
  https://simplemaps.com/data/us-zips
- FCC LMS, *TV Public Database Downloads (`tv-study-custom.zip`, `Current_LMS_Dump.zip`)*:
  https://enterpriseefiling.fcc.gov/dataentry/public/tv/lmsDatabase.html
- FCC Media Bureau, *Daily TV Service Contour Data Points (NLSC, 47 CFR § 73.619)*:
  https://transition.fcc.gov/bureaus/mb/databases/map/TV_service_contour_current.zip and
  https://www.fcc.gov/content/contour-demo-fcc-contour-api
- FCC, *Significantly Viewed TV Stations List (47 CFR § 76.54)*:
  https://www.fcc.gov/general/significantly-viewed-list
- FCC, *DTV Reception Maps*:
  https://www.fcc.gov/media/engineering/dtvmaps
- FCC, *Online Public Inspection File (OPIF) API*:
  https://publicfiles.fcc.gov/developer
- RabbitEars.info, *Signal Search & Market Listings*:
  https://www.rabbitears.info/searchmap.php and https://www.rabbitears.info/market.php
- PBS, *TV Schedules Service (TVSS) API Docs* & public ZIP localization:
  https://docs.pbs.org/docs/tvss-api/overview/ and
  https://localization.services.pbs.org/localize/zipcode/49036/
- *The Nielsen Company (US), LLC v. Truck Ads, LLC*, No. 08 C 6446 (N.D. Ill. 2011)
  (Nielsen DMA copyright ruling); 47 CFR § 76.55(e).
- Cloudflare, *Managed Transforms — Add Visitor Location Headers*:
  https://developers.cloudflare.com/rules/transform/managed-transforms/reference/
- MaxMind, *GeoLite2 Free Geolocation Data*, *EULA*, and *US Accuracy Comparison*:
  https://dev.maxmind.com/geoip/geolite2-free-geolocation-data,
  https://www.maxmind.com/en/geolite2/eula,
  https://www.maxmind.com/en/geoip2-accuracy-comparison
- DB-IP, *IP to City Lite (CC BY 4.0)*:
  https://db-ip.com/db/download/ip-to-city-lite
- Schedules Direct, *JSON API `20141201` Specification*:
  https://github.com/SchedulesDirect/JSON-Service/wiki/API-20141201 and
  https://www.schedulesdirect.org/
- TV Media Inc. (Univerus Media), *TV Media API v4* and *XMLTVListings API*:
  https://developer.tvmedia.ca/ and https://www.xmltvlistings.com/help/api
- Gracenote (Nielsen), *Developer Portal*:
  https://developer.tmsapi.com/ and https://www.gracenote.com/
- TitanTV, Inc.:
  https://www.titantv.com/ and https://www.titantvinc.com/
- EPGShare01:
  https://epgshare01.online/epgshare01/
- `iptv-org/epg`:
  https://github.com/iptv-org/epg
- GitHub open-source EPG & FCC tools:
  [jef/zap2xml](https://github.com/jef/zap2xml) ([Wiki](https://github.com/jef/zap2xml/wiki/Retrieving-Lineup-ID)),
  [jesmannstl/zap2xml](https://github.com/jesmannstl/zap2xml),
  [daniel-widrick/GraceNoteScraper](https://github.com/daniel-widrick/GraceNoteScraper),
  [th0ma7/gracenote2epg](https://github.com/th0ma7/gracenote2epg),
  [edit4ever/script.module.zap2epg](https://github.com/edit4ever/script.module.zap2epg),
  [sunsettrack4/script.service.easyepg-lite](https://github.com/sunsettrack4/script.service.easyepg-lite),
  [kmitchel/titantv-grabber](https://github.com/kmitchel/titantv-grabber),
  [acidjesuz/EPGTalk](https://github.com/acidjesuz/EPGTalk),
  [vcicio/US-EPG](https://github.com/vcicio/US-EPG),
  [toorone/EPGarr](https://github.com/toorone/EPGarr),
  [r0shi/adfall](https://github.com/r0shi/adfall),
  [jesmannstl/tvlogos](https://github.com/jesmannstl/tvlogos)
- FCC TV Query lightweight export (`list=4`):
  https://transition.fcc.gov/fcc-bin/tvq?state=MI&serv=DTV&vac=3&list=4&size=9
  and FCC Developer API ToS: https://www.fcc.gov/developer/api-terms-of-service
- Peer media server Live TV / EPG docs:
  [Jellyfin](https://jellyfin.org/docs/general/server/live-tv/),
  [Emby Premiere](https://emby.media/premiere.html),
  [Plex Pass](https://www.plex.tv/plex-pass/),
  [Channels DVR](https://getchannels.com/dvr-server/),
  [Dispatcharr](https://github.com/Dispatcharr/Dispatcharr),
  [HDHomeRun / SiliconDust](https://github.com/Silicondust/documentation)
- VIPTV codebase references:
  `backend/server/src/engine_v3/live/{lineup.rs,lineup_presets.rs,matcher.rs,gaps.rs,gaps/edits.rs,gaps/catalog.rs,gaps/suggestions.rs,epg_janitor.rs,organize_http.rs}`,
  `backend/server/src/provider/public_guide.rs`,
  `backend/server/src/routes.rs`,
  `live/crates/live-match/src/callsign.rs`,
  `app/composeApp/src/commonMain/kotlin/org/viptv/app/features/live/{LiveOrganizeScreen.kt,TvLiveOrganizeScreen.kt,LineupReviewPanel.kt}`,
  `design/specs/behavior/live-lineup-review.md`
