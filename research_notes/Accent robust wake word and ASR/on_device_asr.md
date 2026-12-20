# On-device ASR models for accented (Trinidadian / Caribbean) English on Android

Context: the app currently runs sherpa-onnx `sherpa-onnx-streaming-zipformer-en-kroko-2025-08-06` (streaming zipformer) on a Galaxy S25 (Snapdragon 8 Elite). Research done 2026-12-19 with a 16-call budget, so coverage is uneven. Several candidates from the brief (Canary-180M-flash, Kyutai on-device, Voxtral Mini, Granite small, omniASR, Qualcomm AI Hub numbers, Samsung on-device) could not be checked. They are listed under Gaps.

## Q1. Which phone-sized open-weight models do best on accented English?

### Takeaway
No independent benchmark tests any model on Trinidadian English. On the closest independent multi-accent data, NVIDIA's 0.6B FastConformer family (Parakeet TDT v2/v3) and Qwen3-ASR-0.6B are the most accurate models of phone size. Whisper large v2/v3 score clearly worse. The best streaming model of comparable size is NVIDIA Nemotron Speech Streaming EN 0.6B, a cache-aware FastConformer RNN-T. On generic benchmarks it is about as accurate as Parakeet while streaming at 80 ms to 1.12 s chunks. Moonshine v2 (34M/123M/245M, streaming) is the best small option on generic benchmarks, but nobody has published accent results for it.

### Cited Findings
- **AppTek call-centre multi-accent benchmark (arXiv 2604.27543, independent, 2026).** It covers 14 accents: Australian, Canadian, Chinese, British, Scottish, Welsh, Irish, Indian, Mexican, Singaporean, AAVE, General US, Southern US and South African. **No Caribbean accent is included.** Average WER with Silero-VAD segmentation:
  - Parakeet TDT 0.6B v3: 9.2. Parakeet TDT 0.6B v2: 9.6.
  - Qwen3-ASR 0.6B: 9.2. Qwen3-ASR 1.7B: 8.3 (best overall).
  - Canary-Qwen 2.5B: 9.2. Canary-1B v2: 11.2.
  - Phi-4-multimodal 5.6B: 10.0. Kyutai STT 2.6B: 11.3.
  - Granite Speech 3.3: 2B 13.3, 8B 11.9.
  - Whisper large v3: 15.0. Whisper large v2: 16.0.
  
  Per-accent results:
  - Parakeet v3: General US 5.5, AAVE 8.1, Indian 9.7, South African 9.6, Singaporean 12.4, Chinese 12.9.
  - Whisper v3: General US 9.9, AAVE 15.3, South African 19.1.
  
  Canary-180M/1B-flash, Moonshine and the smaller Whisper sizes were not tested. — [AppTek Call-Center Dialogues, arXiv 2604.27543](https://arxiv.org/html/2604.27543)
- Same paper: the gap between a model's best and worst accent does not follow its average WER. Canary-1B's gap is 26% at an 11.2% average, while Parakeet v3's gap is 48%. For several models the best-to-worst accent gap is more than 10 points absolute. (This is from the search summary of the paper.) — [arXiv 2604.27543](https://arxiv.org/html/2604.27543)
- CARB accent/phonetic-ambiguity dataset (2026): Parakeet-tdt-0.6B had the lowest overall WER (12.4%), with Whisper at 12.7%. Error ratios roughly double, by factors of 1.4 to 2.3, from native to heavily accented speech. This comes from a search summary; I did not fetch the full paper. — [CARB, arXiv 2611.41260](https://arxiv.org/pdf/2611.41260)
- **EdAcc** (Edinburgh International Accents of English) is about 40 h of video-call conversations covering many L1/L2 English varieties. The best model averaged 19.7% WER, against 2.7% on US read speech. All models degrade on Jamaican, Indonesian, Nigerian and Kenyan speakers; an earlier abstract version named Indian, Jamaican and Nigerian. Whisper and a commercial model were more consistent across accents than wav2vec2. The summaries I saw did not mention Trinidadian. This is the only standard benchmark with a Caribbean (Jamaican) subset. — [EdAcc paper, arXiv 2303.18110](https://arxiv.org/abs/2303.18110); [EdAcc dataset page](https://groups.inf.ed.ac.uk/edacc/edacc.pdf)
- **Nemotron Speech Streaming EN 0.6B** (NVIDIA; vendor-reported). It has 600M parameters and a 24-layer cache-aware FastConformer encoder with an RNN-T decoder. It was trained on about 250k h of mostly US-focused English and outputs punctuation and capitalisation. Average WER on the Open ASR Leaderboard sets:
  - 6.93 at 1.12 s chunk
  - 7.07 at 0.56 s
  - 7.67 at 0.16 s
  - 8.43 at 0.08 s
  
  Licence: NVIDIA Open Model License (commercial use allowed). Checkpoint dated 13 Mar 2026. A multilingual successor, **Nemotron 3.5 ASR Streaming 0.6B** (40 language-locales), was announced on 4 Jun 2026. — [HF model card](https://huggingface.co/nvidia/nemotron-speech-streaming-en-0.6b); [Nemotron 3.5 card](https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b)
- **Independent streaming comparison** ("Pushing the Limits of On-Device Streaming ASR", arXiv 2604.14493). It used ESB English sets on an AMD EPYC CPU, not a phone. Average WER:
  - Nemotron-0.6B int4 ONNX (0.67 GB): 8.20 at 0.56 s delay, 8.89 at 0.16 s
  - Nemotron-0.6B fp PyTorch: 7.28
  - Parakeet TDT-0.6B-v3 in chunked mode: 12.83 at 2.4 s
  - Canary-1B-v2: 12.45 at 4.8 s
  - Qwen3-ASR-1.7B: 10.45 at 2.4 s
  - Whisper Small chunked: 24.74 at 3 s
  
  Conclusion: offline models (Parakeet, Canary, Whisper, Qwen3) degrade a lot when forced into chunked streaming. The int4 ONNX Nemotron was the recommended on-device pick. — [arXiv 2604.14493v2](https://arxiv.org/html/2604.14493v2)
- **Moonshine v2** (Feb 2026, Useful Sensors / Moonshine AI; vendor-reported). It is a streaming encoder with sliding-window attention.

  | Size | Params | Avg Open-ASR WER | Latency on M3 MacBook |
  |---|---|---|---|
  | Tiny | 34M | 12.01 | 50 ms |
  | Small | 123M | 7.84 | 148 ms |
  | Medium | 245M | 6.65 | 258 ms |

  For comparison, Whisper Small took 1940 ms and Whisper large v3 took 11,286 ms. The licence is described only as "permissive", and the paper has no accent evaluation. — [Moonshine v2, arXiv 2602.12241](https://arxiv.org/html/2602.12241v1)
- Kroko-ASR: one paper's table lists the offline Kroko-ASR-XL-EN (148M) at 10.52 average WER. I found **no published WER** for the streaming `en-kroko-2025-08-06` model the app uses. Its HF card is empty except for a pointer to the Banafo/Kroko-ASR licence. — [search summary of arXiv 2604.14493](https://arxiv.org/html/2604.14493v2) (this attribution is uncertain; the fetched page did not mention Kroko); [kroko sherpa card](https://huggingface.co/csukuangfj/sherpa-onnx-streaming-zipformer-en-kroko-2025-08-06)
- Kroko licence: the Kroko Community Model License 2.1 limits commercial use to licensees with less than US$1M group revenue unless a separate agreement is signed. An older README described a dual non-commercial/paid licence. — [KrokoMusci licence page](https://huggingface.co/Banafo/KrokoMusci); [Kroko-ASR README mirror](https://huggingface.co/sheldonrobinson/Kroko-ASR/blob/main/README.md)

### Inferences
- The current Kroko zipformer is small, has no published accuracy, and its licence restricts commercial use. Moving to a 0.6B FastConformer is the most evidence-backed upgrade. For true streaming that means Nemotron Speech Streaming EN 0.6B (int4 ONNX, about 0.67 GB). Parakeet TDT 0.6B v3 is the alternative for non-streaming final-pass re-decoding of each utterance after VAD endpointing. A hybrid is possible: stream partials from a small or medium model for barge-in and turn-taking, then re-transcribe the finished utterance with Parakeet.
- Accent robustness mostly tracks training-data scale. Parakeet and Nemotron both draw on NVIDIA's large English training sets and lead on AAVE, Indian and South African speech, so they are the best bet for Trinidadian English. This is inferred, not measured.

### Gaps
- No Trinidadian or Caribbean WER exists for any of these models. EdAcc's Jamaican subset is the closest public benchmark. I did not get EdAcc numbers per model per accent, and I did not check whether EdAcc includes Trinidadian speakers.
- I did not fetch Open ASR Leaderboard values for Canary-180M-flash, Whisper tiny/base/small, distil-whisper, Kyutai STT 1B, Voxtral Mini, Granite speech, omniASR or Phi-4.
- No accent evaluation of Moonshine v2 was found.

## Q2. Caribbean/Trinidadian-specific evidence

### Takeaway
There are no published Trinidad-specific ASR results. The main Caribbean resource is a BBC Caribbean corpus of about 28k 30-second clips, roughly 233 h by my arithmetic. UWI used it in the Caribbean Voices hackathon (Nov–Dec 2025, finals at UWI St. Augustine, Trinidad), and the TRIDENT paper fine-tunes Whisper-medium on it. Fine-tuning on Caribbean data, not swapping base models, gave the largest gains reported: on Jamaican Patois, 89% WER for pre-trained Whisper Large fell to 30% for fine-tuned Whisper Medium.

### Cited Findings
- Caribbean Voices AI Hackathon (UWI AI Innovation Centre on Zindi):
  - Data: about 28,000 manually transcribed 30 s BBC Caribbean clips. Metric: WER.
  - Eligibility: CARICOM countries, including Trinidad and Tobago.
  - Dates: Phase 1 ran 17 Nov to 7 Dec 2025, with live pitches on 13 Dec 2025 in St. Augustine.
  - Winning scores and the models winners used are not shown on the page.
  
  — [Zindi competition page](https://zindi.world/competitions/caribbean-voices-hackathon)
- TRIDENT (arXiv 2512.10741, Dec 2025) on Caribbean-accented emergency speech:
  - It LoRA fine-tunes openai/whisper-medium (r=16, α=32) on the BBC Caribbean corpus. It reports no WER for its own model.
  - It cites Madden et al.: pre-trained Whisper Large 89% WER on Jamaican Patois, fine-tuned Whisper Medium 30% (42.58 h corpus).
  - It notes that stressed speakers shift toward basilectal (creole-heavy) speech.
  - INT4 Whisper-medium is about 400 MB and runs about 10 s per 30 s of audio on a Raspberry Pi 5.
  
  — [TRIDENT](https://arxiv.org/html/2512.10741v1)
- Trinidadian and Guyanese English carry Hindustani and South Asian influence alongside creole features. — [Wikipedia: Caribbean English](https://www.wikipedia.org/wiki/Guyanese_English)

### Inferences
- The highest-leverage route is a small accent-adaptation set: the BBC Caribbean data, possibly the hackathon data, plus the user's own recordings. That data could fine-tune Parakeet or Nemotron with NeMo, or tune biasing and hotwords. A base-model swap alone is likely to help only modestly.
- The South Asian influence on Trinidadian English suggests models that do well on Indian English (Parakeet v3: 9.7) may transfer partly. This is speculative.

### Gaps
- Hackathon leaderboard scores and winning approaches. The BBC Caribbean data licence and whether it is available outside the competition.

## Q3. On-device feasibility (size, streaming, runtime, licence)

### Takeaway
sherpa-onnx (v2.0.x, Oct–Dec 2026) supports NeMo transducers, including streaming ones, and hotwords on streaming NeMo transducers. It also supports Moonshine v2, Whisper and Canary. Community int4 ONNX exports of Nemotron streaming use sherpa-onnx's export script. Whether an official pre-converted Nemotron streaming package exists for sherpa-onnx is unconfirmed.

### Cited Findings
- **sherpa-onnx release notes** ([releases](https://github.com/k2-fsa/sherpa-onnx/releases)):
  - **v2.0.0 (23 Oct 2026):** "hotwords work with streaming NeMo transducers". Also a Moonshine v2 decoder fix, Canary language mapping, and documentation of reproducible F-Droid Android AAR builds.
  - **v2.0.2 (19 Nov):** export scripts for "Parakeet Ultra" and "Parakeet Redux", "Parakeet TDT packages", a fix to "buffered streaming for NeMo Parakeet Unified", and hotwords given as tokens.
  - **v2.0.4 (9 Dec):** NeMo transducer metadata handling, streaming NeMo CTC endpointing, Zapformer transducer support (offline and streaming), and Vosk ONNX support (non-streaming).
  - **v1.13.8 (10 Sep):** hallucination fixes on silent audio for Moonshine v2 and Cohere Transcribe.
- From a search snippet I did not verify: sherpa-onnx v1.13.6 shipped Android arm64/armv7 APKs for Parakeet TDT v2 (offline), and v1.13.5 "re-exported nemotron-3.5-asr-streaming-0.6b to ONNX". — [sherpa-onnx releases](https://github.com/k2-fsa/sherpa-onnx/releases)
- The sherpa-onnx docs page for English online transducers lists only the 2023 zipformer and LSTM models. It does not list NeMo or Kroko streaming models, so the docs lag behind the releases. — [sherpa online transducer docs](https://k2-fsa.github.io/sherpa/onnx/pretrained_models/online-transducer/index.html); offline NeMo transducer page: [docs](https://csukuangfj.github.io/sherpa/onnx/pretrained_models/offline-transducer/nemo-transducer-models.html)
- Nemotron 3.5 streaming ONNX community exports:
  - jeffpeng3: INT4, encoder chunk sizes from 80 ms to 1120 ms, 560 ms recommended, export based on sherpa-onnx's script.
  - onnx-community int4 (onnxruntime-genai).
  - The sherpa-onnx maintainer (csukuangfj) opened an HF discussion asking about ONNX export for sherpa-onnx.
  
  — [jeffpeng3 int4](https://huggingface.co/jeffpeng3/nemotron-3.5-asr-multi-encoder-int4); [onnx-community int4](https://huggingface.co/onnx-community/nemotron-3.5-asr-streaming-0.6b-onnx-int4); [HF discussions](https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b/discussions)
- Nemotron EN 0.6B also ships a GGUF q8_0 for the NeMo-Speech.cpp C++ runtime, and NVIDIA TensorRT-Edge-LLM documents Nemotron 3.5 ASR. — [HF card](https://huggingface.co/nvidia/nemotron-speech-streaming-en-0.6b); [TensorRT-Edge-LLM](https://nvidia.github.io/TensorRT-Edge-LLM/0.12.1/developer_guide/models/nemotron3_5_asr.html)
- Size and speed comparison (CPU, not phone): Nemotron int4 ONNX is 0.67 GB with CPU RTFx 7.20 at 0.56 s chunks and 2.87 at 0.16 s, on 32 EPYC cores. The authors expect consumer hardware to have less headroom. — [arXiv 2604.14493v2](https://arxiv.org/html/2604.14493v2)
- The Moonshine v2 C++ library runs on ONNX Runtime CPU (repo moonshine-ai/moonshine). — [arXiv 2602.12241](https://arxiv.org/html/2602.12241v1)
- Qualcomm AI Hub has a Zipformer model page (mobile). I did not fetch the details. — [Qualcomm AI Hub zipformer](https://aihub.qualcomm.com/mobile/models/zipformer)
- Android platform recognizer:
  - `SpeechRecognizer.createOnDeviceSpeechRecognizer()` throws if no on-device recognizer is present. Use `isOnDeviceRecognitionAvailable` and `checkRecognitionSupport` first.
  - Partial results replace the previous partial.
  - The official reference warns that the base API may stream audio to servers.
  - One unofficial blog reports ERROR_NETWORK offline on Android 15 and earlier.
  
  — [Meta docs on Android speech](https://developers.meta.com/vr/documentation/android-apps/speech-recognition/); [Android reference](https://developer.android.com/reference/android/speech/SpeechRecognizer); [blog, unverified](https://xckevin.github.io/en/blog/android-on-device-speech-recognition/)
- New in Dec 2026: VoxNexus-ASR-v1, "Compact On-Device Streaming Speech Recognition" (Tencent-affiliated authors; paper under CC-BY 4.0). sherpa-onnx's 17 Dec "mt-models" release includes a VoxNexus MT 0.6B. I could not read the PDF for parameters or WER. — [arXiv 2612.14803](https://arxiv.org/pdf/2612.14803)

### Inferences
- Feasibility on the S25 (Snapdragon 8 Elite) for Nemotron 0.6B int4: CPU RTFx of about 3–7 on 32 server cores suggests near real time on the phone at 0.56 s chunks, but it is tight at 0.16 s chunks. This needs a test on the device. Moonshine v2 Small or Medium (123M/245M) is a lighter streaming alternative with better published latency.
- Practical shortlist, in priority order:
  1. Nemotron Speech Streaming EN 0.6B, int4 ONNX through sherpa-onnx's NeMo streaming transducer path, with hotwords.
  2. Moonshine v2 Small or Medium in sherpa-onnx.
  3. Parakeet TDT 0.6B v3 offline as a second pass after VAD.
  4. Any of these fine-tuned on Caribbean data.

### Gaps
- Phone RTF measurements for any of these models on a Snapdragon 8 Elite.
- QNN/NPU builds of Nemotron, Parakeet or Moonshine on Qualcomm AI Hub.
- Licence text for Moonshine v2.
- Canary-180M-flash, Kyutai, Voxtral Mini, Granite, omniASR/MMS and Samsung on-device ASR were not researched in this pass.
- I did not confirm whether hotwords work with Moonshine or Whisper in sherpa-onnx. Contextual biasing there is documented for transducers.
