# Bundled timezone rules

`timezones.json.gz` is generated public-domain IANA tzdb 2026c data, covering
1970-01-01 through 2200-01-01 UTC (exclusive), including aliases: 598 names and
93,801 offset periods. Offsets and UTC boundaries are integer milliseconds.
The uncompressed JSON SHA-256 is
`3f505a43b68cfa4f26dc5ec3d2cf91f8cbca7af39799ff9b6d30a25fc5e7a4a5`.

Source: [IANA timezone database](https://data.iana.org/time-zones/tz-link.html).
Generator: `python3 scripts/generate_timezones.py --zoneinfo /usr/share/zoneinfo`.
Normal builds package the artifact without consulting the operating system or
network. See [scheduling](../../../docs/scheduling.md) for the immutable rule and
update policy. Do not regenerate implicitly during a build or runtime startup.
