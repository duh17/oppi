# Hosted HTML Proof Corpus — Third-Party Attribution & Licenses

This directory holds E2E test fixtures for `HostedHTMLProofCorpusE2ETests`.
Every third-party file copied from the [three.js](https://github.com/mrdoob/three.js/tree/r187) repository at tag `r187` is listed below with its upstream URL and license.

## Three.js r187 Example HTML & CSS

Licensed under the **MIT License** (Copyright © 2010–2026 three.js authors; [three.js LICENSE](https://github.com/mrdoob/three.js/blob/r187/LICENSE)).
Each example HTML file keeps upstream code intact except for pinning its import map to `three@0.187.0` (or `three@0.160.0` for `misc_controls_orbit_r160.html`) and pointing local sibling asset paths (`./...`) to this folder.

| Local File | Upstream Source (`mrdoob/three.js` @ `r187`) | License |
| --- | --- | --- |
| `main.css` | https://github.com/mrdoob/three.js/blob/r187/examples/main.css | MIT (three.js authors) |
| `webgl_geometry_cube.html` | https://github.com/mrdoob/three.js/blob/r187/examples/webgl_geometry_cube.html | MIT (three.js authors) |
| `webgl_animation_skinning_morph.html` | https://github.com/mrdoob/three.js/blob/r187/examples/webgl_animation_skinning_morph.html | MIT (three.js authors) |
| `webgl_loader_gltf_variants.html` | https://github.com/mrdoob/three.js/blob/r187/examples/webgl_loader_gltf_variants.html | MIT (three.js authors) |
| `webgl_materials_physical_clearcoat.html` | https://github.com/mrdoob/three.js/blob/r187/examples/webgl_materials_physical_clearcoat.html | MIT (three.js authors) |
| `webgl_postprocessing_unreal_bloom_selective.html` | https://github.com/mrdoob/three.js/blob/r187/examples/webgl_postprocessing_unreal_bloom_selective.html | MIT (three.js authors) |
| `misc_controls_orbit_r160.html` | https://github.com/mrdoob/three.js/blob/r187/examples/misc_controls_orbit.html | MIT (three.js authors; import map pinned to `three@0.160.0` on unpkg) |

## Three.js r187 Third-Party Models, Textures & HDRs

| Local File(s) | Upstream Source (`mrdoob/three.js` @ `r187`) | Author / Attribution & License |
| --- | --- | --- |
| `RobotExpressive.glb` | https://github.com/mrdoob/three.js/blob/r187/examples/models/gltf/RobotExpressive/RobotExpressive.glb<br>README: https://github.com/mrdoob/three.js/blob/r187/examples/models/gltf/RobotExpressive/README.md | **CC0 1.0** — Model by Tomás Laulhé (Quaternius); modifications (facial expression morph targets, FBX2GLTF conversion, material cleanup) by Don McCurdy. |
| `MaterialsVariantsShoe.gltf`<br>`MaterialsVariantsShoe.bin`<br>`diffuseBeach.jpg`<br>`diffuseMidnight.jpg`<br>`diffuseStreet.jpg`<br>`normal.jpg`<br>`occlusionRougnessMetalness.jpg` | https://github.com/mrdoob/three.js/tree/r187/examples/models/gltf/MaterialsVariantsShoe/glTF<br>README: https://github.com/mrdoob/three.js/blob/r187/examples/models/gltf/MaterialsVariantsShoe/README.md | **CC BY 4.0** (https://creativecommons.org/licenses/by/4.0/) — Copyright 2020 Shopify, Inc. Resized variant from Khronos glTF-Sample-Models (`MaterialsVariantsShoe`). |
| `quarry_01_1k.hdr` | https://github.com/mrdoob/three.js/blob/r187/examples/textures/equirectangular/quarry_01_1k.hdr | **CC0 1.0** — "Quarry 01" HDRI by Sergej Majboroda via Poly Haven / HDRI Haven (https://polyhaven.com/a/quarry_01, credited in `webgl_loader_gltf_variants.html`). |
| `Scratched_gold_01_1K_Normal.png` | https://github.com/mrdoob/three.js/blob/r187/examples/textures/pbr/Scratched_gold/Scratched_gold_01_1K_Normal.png<br>Note: https://github.com/mrdoob/three.js/blob/r187/examples/textures/pbr/Scratched_gold/Scratched_gold.txt | **CC0 1.0** — "Scratched Gold 01" PBR normal map by Dorian Zgraggen via cgbookcase.com (https://www.cgbookcase.com/textures/scratched-gold-01). |

## Assets Replaced for Clear Redistribution Licensing

The following upstream textures in `three.js` r187 either do not allow open redistribution or carry no stated license in the three.js repository, so they were replaced with cleanly licensed equivalents under the same filenames so the example HTML files remain unmodified:

| Local File(s) | Upstream Asset Replaced | Replacement & License |
| --- | --- | --- |
| `px.hdr`, `nx.hdr`, `py.hdr`, `ny.hdr`, `pz.hdr`, `nz.hdr` | `examples/textures/cube/pisaHDR/*.hdr` (Paul Debevec Light Probe Image Gallery — copyrighted, no open redistribution license) | **CC0 1.0** — 256×256 Radiance RGBE cubemap faces converted directly from `quarry_01_1k.hdr` (Poly Haven CC0 1.0 by Sergej Majboroda). |
| `crate.gif` | `examples/textures/crate.gif` (legacy NeHe tutorial texture — no license stated in three.js) | **Original Oppi fixture (repo license)** — Procedurally generated 256×256 wooden crate GIF. |
| `Carbon.png`, `Carbon_Normal.png` | `examples/textures/carbon/Carbon.png`, `Carbon_Normal.png` (no license stated in three.js) | **Original Oppi fixture (repo license)** — Procedurally generated 256×256 2×2 twill carbon-fiber albedo and tangent-space normal map PNGs. |
| `Water_1_M_Normal.jpg` | `examples/textures/water/Water_1_M_Normal.jpg` (no license stated in three.js) | **Original Oppi fixture (repo license)** — Procedurally generated 256×256 seamless multi-octave wave tangent-space normal map JPG. |
| `golfball.jpg` | `examples/textures/golfball.jpg` (no license stated in three.js) | **Original Oppi fixture (repo license)** — Procedurally generated 256×256 hexagonal dimple tangent-space normal map JPG. |

## Original Oppi Corpus Fixtures

All other files in this directory (`01-bare-imports.html` through `11-sibling-file.html`, `11-data.json`, `.hidden.json`, `lib_d3.html`, `lib_chartjs.html`, `lib_leaflet.html`, `leaflet-regions.geojson`, and `cdn_asset_fetch_probe.html`) are original Oppi test fixtures covered by this repository's license.
