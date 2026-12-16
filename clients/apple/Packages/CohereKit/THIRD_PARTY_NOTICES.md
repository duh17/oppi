# Third-Party Notices

CohereKit carries two pieces of third-party material beyond Oppi's own Cohere engine
code: the Silero VAD Core ML artifact and two Metal math routines from MLX.

## Silero VAD v6 Core ML Artifact

CohereKit bundles the compiled Core ML voice-activity model at:

- `Sources/CohereKit/Resources/silero_vad.mlmodelc`

and loads it through:

- `Sources/CohereKit/CohereSileroVAD.swift` (ported from Yuwp's
  `Sources/NativeASR/SileroVAD.swift`)

Provenance:

1. Original model: `snakers4/silero-vad`
   - Upstream: <https://github.com/snakers4/silero-vad>
   - License: MIT
   - Copyright: Silero Team
2. Apple-platform Core ML conversion used for the bundled artifact:
   - Upstream: <https://huggingface.co/FluidInference/silero-vad-coreml>
   - Model card attribution: "Developed by: Silero Team (original), converted by FluidAudio"
   - License: MIT
   - Credit: FluidInference / FluidAudio for the Core ML conversion

The bundled artifact is the compiled Core ML form of that converted model, not the
original PyTorch release.

### Silero VAD License (MIT)

```text
MIT License

Copyright (c) 2020-present Silero Team

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## MLX Metal Math Routines

CohereKit adapts two small routines from MLX's Metal kernels:

- `cohere_head_erf` in `Sources/CohereKit/CohereAlignmentHeads.metal`, from MLX's
  `erf` (`mlx/backend/metal/kernels/erf.h`), with `-expm1f(r)` replaced by
  `1 - exp(r)`. MLX's `erf` is based on njuffa's `erff`:
  <https://stackoverflow.com/a/35148199>
- `cohere_sigmoid_bf` in `Sources/CohereKit/CohereEncoder.metal` and `dec_sigmoid_bf` in
  `Sources/CohereKit/CohereDecoder.metal`, from MLX's `Sigmoid`
  (`mlx/backend/metal/kernels/unary_ops.h`), rounded to bfloat.

Provenance:

- Upstream: <https://github.com/ml-explore/mlx>
- License: MIT
- Copyright: © 2023 Apple Inc.

### MLX License (MIT)

```text
MIT License

Copyright © 2023 Apple Inc.

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
