import Foundation

/// Enable only after the separate, data-only release has been verified.
nonisolated enum JapaneseReaderPin {
    static let current: LyricModelStore.Manifest? = candidate
    static let candidate = LyricModelStore.Manifest(
        version: "ja-reader-unidic-1",
        url: URL(string: "https://github.com/iebb/wharf-models/releases/download/ja-reader-unidic-1/JapaneseReadings-UniDic-1.wharfmodel")!,
        sha256: "8f811759142b43b6c0cc803468f68cbded86147d15dda8cd4d0685195df9e2d5",
        files: [
            .init(name: "CHANGES.txt", bytes: 1096, sha256: "d15a0df1d8e27758a230363cd55d5980746e4f0dd2448712697b47c59a927d22"),
            .init(name: "LICENSE.md", bytes: 10924, sha256: "00523fec570c936258149a384188b11fe493465127f20fe9d479e57a6482ecc5"),
            .init(name: "char_vocab.json", bytes: 297227, sha256: "dcd8862812412bfe3af827fc44e46e76c34ba8c43bcd5d72816d051ab119b457"),
            .init(name: "encoder.raw", bytes: 35106229, sha256: "81c0bcbaf6e79a803d5ddda068cf21365e24ebacafd67d203f3d774a5f4ab16c"),
            .init(name: "kana_vocab.json", bytes: 1006, sha256: "17eaa115ed7eddb1514931cca362b6fd6bd866ba10d0b9e56e0be0b20661494c"),
            .init(name: "lexicon.deflate", bytes: 3135684, sha256: "c10918d2c2a31ab33ab89372fe59b2e09efca5749cf4bd0a2c8b4d323252543d"),
            .init(name: "model_meta.json", bytes: 2661, sha256: "db4811e53bc0e1183e3ab59327bad95440896da4ecc2ca7f37cbb33c6f3db8a1"),
            .init(name: "scorer.raw", bytes: 8552797, sha256: "6af73b194a7389dde8f0993db7004df1588ed1fbf0c93070489eb9645579fb45")
        ]
    )

    static let credits = #"""
Japanese Readings for Wharf · ja-reader-unidic-1
Adaptation of ja-furigana small-6l by Didier Marin (didmar), made for on-device use.
Source: https://huggingface.co/didmar/ja-furigana/tree/03a0ef1d91ad5c24de3dc7895ae470d59b3fa0fd
On 2026-12-26: repacked data from FP16 tensors, quantized selected matrices in blocks of 32 to 4 bits, replaced the runtime dictionary with an independent word list built from UniDic 2.1.2 (unidic-lite 1.0.8, BSD option; https://pypi.org/project/unidic-lite/1.0.8/). Used orthography, kana and UniDic token costs. Added two equally weighted whole-word candidates for 烏鵲 (うじゃく and うしゃく) and sorted the new list by UTF-8 key before raw DEFLATE. No upstream dictionary files used in this list. The app uses whole-base groups, not a character split table. No code or inference graphs in this download.
The adapted model and vocabulary are shared under CC BY-SA 4.0: https://creativecommons.org/licenses/by-sa/4.0/
This applies to the data, not the separately distributed player. No endorsement is implied. The original notices follow in LICENSE.md.

This version uses an independently generated UniDic runtime list under its BSD option, not the ja-furigana dictionary files. The original model and runtime notices, including acknowledgments of sources used to make the model, are retained below.

ja-furigana Model Weights & Dictionaries — License and Attributions
===================================================================

License
-------
The model weights (`*.safetensors`, `*.onnx`), vocabularies/metadata (`*.json`),
and derived dictionaries (`dictionaries/*.tsv.gz`) in this repository are licensed
under the Creative Commons Attribution-ShareAlike 4.0 International Public License
(CC BY-SA 4.0):

  https://creativecommons.org/licenses/by-sa/4.0/legalcode

You are free to share and adapt this material for any purpose, including
commercially, provided that you give appropriate credit, provide a link to the
license, indicate if changes were made, and distribute any adapted material under
the same CC BY-SA 4.0 license without applying additional restrictions.


Upstream Attributions
---------------------

1. Pretrained Character Encoders (CC BY-SA 4.0)
   - ku-nlp/deberta-v2-base-japanese-char-wwm
   - ku-nlp/deberta-v2-large-japanese-char-wwm (teacher)
   Kurohashi-Chu-Murawaki Lab, Graduate School of Informatics, Kyoto University.
   Licensed under CC BY-SA 4.0.

2. Cross-Architecture Teacher Backbone (MIT)
   - sbintuitions/modernbert-ja-310m
   Copyright (c) 2025 SB Intuitions. Licensed under the MIT License.

3. UniDic 2.1.2 (via unidic-lite — BSD License)
   Copyright (c) 2011-2013, The UniDic Consortium.
   All rights reserved.
   Redistribution and use in source and binary forms, with or without modification,
   are permitted under the terms of the BSD license (or GPLv2 / LGPLv2.1).
   THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
   WITHOUT ANY EXPRESS OR IMPLIED WARRANTIES.

4. JMdict, JMnedict, and KANJIDIC2 (CC BY-SA 4.0)
   Copyright (c) Electronic Dictionary Research and Development Group (EDRDG).
   https://www.edrdg.org/
   Licensed under CC BY-SA 4.0.

5. JmdictFurigana & JmnedictFurigana (CC BY-SA 4.0)
   By Doublevil (https://github.com/Doublevil/JmdictFurigana).
   Licensed under CC BY-SA 4.0.

6. Japanese Wikipedia & WikipediaAnnotatedCorpus (CC BY-SA 4.0)
   - Japanese Wikipedia contributors (https://ja.wikipedia.org/)
   - Kyoto University WikipediaAnnotatedCorpus (ku-nlp)
   Licensed under CC BY-SA 4.0.

7. NDL Hurigana Corpus — Aozora Bunko (Public Domain / No Copyright)
   National Diet Library Lab (https://github.com/ndl-lab/huriganacorpus-aozora).
   Reference: Sato, Yoshinaga, and Kitsuregawa (2021).

8. ITA Corpus (Unlicense / Public Domain)
   https://github.com/mmorise/ita-corpus

9. pyopenjtalk-plus / OpenJTalk / NAIST-jdic (Modified BSD)
   Used only to generate initial warmup labels during Stage 3A pretraining.

Copyright (c) 2011-2017, The UniDic Consortium
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

 * Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.

 * Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the
   distribution.

 * Neither the name of the UniDic Consortium nor the names of its
   contributors may be used to endorse or promote products derived
   from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

MIT License

Copyright (c) 2026 Didier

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

---

Note on Model Weights & Dictionaries:
The companion ONNX/SafeTensors model weights and Japanese reading dictionaries
hosted at https://huggingface.co/didmar/ja-furigana are licensed separately
under Creative Commons Attribution-ShareAlike 4.0 International (CC BY-SA 4.0).

UniDic 2.1.2 (BSD option), via unidic-lite 1.0.8
https://pypi.org/project/unidic-lite/1.0.8/
https://clrd.ninjal.ac.jp/unidic/back_number.html

Modified for the reader: exported UniDic spellings and written kana,
including inflections, merged duplicate readings using minimum UniDic
word costs and indexed them as compressed UTF-8. Supplemented with
both whole-word alternatives for 烏鵲, independently checked in
Digital Daijisen (Shogakukan) via https://kotobank.jp/word/%E7%83%8F%E9%B5%B2-439656 .
No endorsement is implied. The package's MIT notice is also retained;
no Python package or MeCab code is included in the reading list.

--- unidic-lite-1.0.8/unidic_lite/dicdir/AUTHORS ---

The UniDic Consortium

--- unidic-lite-1.0.8/unidic_lite/dicdir/COPYING ---

unidic-mecab is copyrighted free software by the UniDic Consortium,
and is released under any of the GPL (see the file GPL), the LGPL (see
the file LGPL), or the BSD License (see the file BSD).


--- unidic-lite-1.0.8/unidic_lite/dicdir/BSD ---

Copyright (c) 2011-2013, The UniDic Consortium
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

 * Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.

 * Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the
   distribution.

 * Neither the name of the UniDic Consortium nor the names of its
   contributors may be used to endorse or promote products derived
   from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

--- unidic-lite-1.0.8/LICENSE.unidic ---

Copyright (c) 2011-2017, The UniDic Consortium
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

 * Redistributions of source code must retain the above copyright
   notice, this list of conditions and the following disclaimer.

 * Redistributions in binary form must reproduce the above copyright
   notice, this list of conditions and the following disclaimer in the
   documentation and/or other materials provided with the
   distribution.

 * Neither the name of the UniDic Consortium nor the names of its
   contributors may be used to endorse or promote products derived
   from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

--- unidic-lite-1.0.8/LICENSE ---

Copyright 2020 Paul McCann

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies
of the Software, and to permit persons to whom the Software is furnished to do
so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
"""#
}
