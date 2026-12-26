import Foundation

/// The package contains only data. This exact digest and every file length are compiled into Wharf.
nonisolated enum LyricModelPin {
    static let current: LyricModelStore.Manifest? = candidate
    static let candidate = LyricModelStore.Manifest(
        version: "hypersync-apple-v1",
        url: URL(string: "https://github.com/iebb/wharf-models/releases/download/hypersync-apple-v1/HyperSync-420M-Apple-v1.wharfmodel")!,
        sha256: "88ee464e3ad17b06e981e44d9e95434eb9ae42d42758ae7e47d401d51b23e05f",
        files: [
            .init(name: "CHANGES.txt", bytes: 382, sha256: "0c1095a07a804897f3cd3646ebe3dab875d0f7be76d37e099e687bd4fb055b1d"),
            .init(name: "LICENSE.md", bytes: 1753, sha256: "61a6b35a501e5838523f9ef9810669d50a8cd327d330b6cdb4d655a74ed8ff32"),
            .init(name: "audio_config.json", bytes: 2103, sha256: "574edd985b91198e83c082d017c528860dfa89f6aae2bf1bd80d5b6c9c44a34c"),
            .init(name: "model_config.json", bytes: 1725, sha256: "bb7a6883cab4b09bd83b7a2af7be26e7e46e61d582c23969abdcf8a0fec6d019"),
            .init(name: "tensors.bin", bytes: 389868184, sha256: "6f6f5d2de48dc517fdc55741d4b6a13e57010575f066d3cf860f109ef89887ee"),
            .init(name: "tensors.idx", bytes: 62089, sha256: "afb3d2e632a43f43685e261036e049df6b0e8bb6d18e88d87fd0af9622b4c9e3"),
            .init(name: "text_config.json", bytes: 2242, sha256: "56a4043f7b6479c8ec30ffc67c3bf5311478e2cb6b7899534ad826d8773de32d"),
            .init(name: "tokenizer/merges.txt", bytes: 1671853, sha256: "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
            .init(name: "tokenizer/tokenizer_config.json", bytes: 12666, sha256: "3ab80063f8511deb9566e6ad438d17b7a6277fcffd52d92854112f19d36bd81c"),
            .init(name: "tokenizer/vocab.json", bytes: 2776833, sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
            .init(name: "vocab_map.json", bytes: 892238, sha256: "e6e7e03790fe8bdb0cb61ceb0248e22522b1c05f9d84dbd54a97f32cd068ba11")
        ]
    )

    static let credits = #"""
HyperSync-420M by HyperAGI
Model licence: CC BY-NC-SA 4.0
https://creativecommons.org/licenses/by-nc-sa/4.0/
https://huggingface.co/HyperAGI/HyperSync-420M/tree/b2e501d5fd2ca4e0987a65d12f9951dfa946e3d2

Changes for iOS: repacked weights for on-device use, compressed selected audio layers and text embeddings to 4 bits and other large weights to 8 bits, and included audio processing tables. Adapted model under CC BY-NC-SA 4.0. For noncommercial use only.

# Model Weights License (CC BY-NC-SA 4.0)

While the source code in this repository is licensed under the **Apache License 2.0**, the pretrained **HyperSync-420M** model weights (`model.safetensors`) distributed on [Hugging Face (`HyperAGI/HyperSync-420M`)](https://huggingface.co/HyperAGI/HyperSync-420M) are licensed under **Creative Commons Attribution-NonCommercial-ShareAlike 4.0 International (CC BY-NC-SA 4.0)**.

## Important Notice on Commercial Use
- **Code (`Apache-2.0`)**: You may freely use, modify, and train your own models commercially using this codebase (provided you train exclusively on commercially licensed datasets).
- **Pretrained Weights (`CC BY-NC-SA 4.0`)**: Restricted to **non-commercial research, evaluation, and personal use**, because several upstream singing voice corpora used during training carry non-commercial academic licenses.

## Upstream Attribution
- **Audio & Text Initialization Backbone**: `Qwen/Qwen3-ForcedAligner-0.6B` & `Qwen/Qwen3-ASR` (Apache-2.0)
- **Public Singing & Mixing Corpora**:
  - `GTSinger` (9-language singing & paired speech, CC BY-NC-SA 4.0)
  - `Silasimo/SynthGT` (English singing forced alignment corpus, CC BY-NC-SA 4.0)
  - `Opencpop` & `M4Singer` (Mandarin singing corpora, non-commercial research)
  - `CSD` (Children's Song Dataset, CC BY-NC-SA 4.0)
  - `MUSDB18` & `Slakh2100` (Multi-track accompaniment mixing pools)
  - `MTG-Jamendo` (Non-overlapping artist-filtered stereo tracks, strictly disjoint from JamendoLyrics test set, CC BY-NC-SA 4.0)
- **Public Speech Corpora**:
  - `AISHELL-1` (Apache-2.0), `LibriSpeech` (CC BY 4.0), `MLS` (CC BY 4.0), `ASCEND` (CC BY-NC-SA 4.0)

For full legal terms of CC BY-NC-SA 4.0, see: https://creativecommons.org/licenses/by-nc-sa/4.0/

HyperSync source · Copyright 2026 HyperSync Contributors
https://github.com/HyperAGILab/HyperSync/tree/36edbe210f4b23fec8df24fa8dab26264db87fa6
Native port and changes for Wharf: Swift text preparation, word timing and storage; C++ and Accelerate for signal processing and inference. Includes adaptations of the Apache-2.0 Qwen and Transformers audio and text encoders. No endorsement by the original authors.

Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

   1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License.

      "Derivative Works" shall mean any work, whether in Source or Object
      form, that is based on (or derived from) the Work.

   2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

   3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      patent license to make, have made, use, offer to sell, sell, import,
      and otherwise transfer the Work.

   4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      give any other recipients of the Work or Derivative Works a copy of
      this License and retain all copyright, patent, trademark, and
      attribution notices.

   5. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE.

   Copyright 2026 HyperSync Contributors

   Note: Model weights released in GitHub Releases are licensed separately
   under CC BY-NC-SA 4.0 (see WEIGHTS_LICENSE.md) due to upstream training
   corpora licensing.
"""#
}
