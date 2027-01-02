# Captured master contracts

Captured from Seafoam-Labs/Aqueous commit
`5833b2b269fa872aed6becaa07e0fa5531dc0955`, helper 1.5.4, protocol 1.
`provenance.json` records exact production compositor/helper/aqueousctl and patched
wlroots hashes, build flags and fixture hashes. JSON schemas are copied from that
commit under GPL-3.0-only; the license is included. Live replies were captured in
private HOME/XDG paths with two headless outputs. They contain no host configuration.

Capture/build entry points are `scripts/build-aqueous-master.py` and
`scripts/aqueous-master-inventory.py`; they resolve the latest Aqueous commit
configured in `scripts/aqueous-target.json` unless given an explicit revision,
and record the captured revision in `provenance.json`. `schema-test-requirements.txt` records the
private validator environment for upstream adversarial tests. Capture XMLs have
their own retained MIT notices and provenance in `bindings/protocols/inputs.json`.
Older fixtures in `tests/fixtures/aqueous` remain historical compatibility data.

The previous 0.8.0 contract bundle is retained in `../aqueous-080`.
