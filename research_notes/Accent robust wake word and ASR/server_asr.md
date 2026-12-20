# Self-hostable server ASR for accented English (Trinidadian / Caribbean focus)

Research date: 2026-12-19. About 17 tool calls. Several PDFs could not be parsed (no PDF library locally), so some tables come from HTML versions or search summaries; this is flagged where it applies.

## Q1. Which models top accented-English benchmarks?

### Takeaway
No public benchmark scores any model on Trinidadian English. On the independent accented data that exists (EdAcc Jamaican, AfriSpeech), the strongest open models to self-host are **NVIDIA Parakeet TDT 0.6B v2/v3**, **Whisper large-v3**, and **distil-whisper-large-v3.5**. They roughly match the best cloud APIs (GPT-4o-transcribe, Gemini, Azure). **Qwen3-ASR 1.7B** leads on its own vendor-built accent set. Speech-LLM ASR models (Canary-Qwen, Granite, Phi-4, Voxtral Mini 3B) collapse on conversational accented speech in one independent benchmark.

### Cited Findings
**Caribbean-specific numbers (scarce):**
- In the original EdAcc paper (Sanabria et al., 2023), Whisper large scored 19.7% WER on the EdAcc test set and 16.4% on dev. A commercial engine scored 18.7% and wav2vec2.0 36.1%, against about 2.7% for Whisper on US read speech. The paper names **Jamaican**, Indian and Nigerian English as the worst varieties, but gives per-variety WER only as a chart, with no table. No Trinidadian or Bajan rows are reported. The corpus has about 40 h of dyadic video calls, more than 40 self-reported accents and 51 first languages, and is licensed CC-BY-SA. — [EdAcc paper (ar5iv)](https://ar5iv.labs.arxiv.org/html/2303.18110); [arXiv 2303.18110](https://arxiv.org/pdf/2303.18110)
- An independent community run on EdAcc, Oct 2026, 548 clips in shard 1 with 5 repeats, measured **Jamaican English at 19.9% WER for Parakeet "Ultra" (via FluidAudio)** and 28.2% for Apple SpeechAnalyzer. Mainstream US was 9.2% and 12.7%, and Nigerian 18.5% and 23.1%. Overall shard 1: Parakeet Ultra 13.3%, Parakeet v2 15.7%, sherpa-onnx Parakeet v2 int8 16.3%, Apple 17.4%, WhisperKit large-v3-turbo 23.5% (19.8% with its gate off). The full run, 17,528 clips (31.4 h), gave Parakeet Ultra 13.8% and Apple 17.2%. Caveat: many accent cells have only 1–2 speakers. — [clarity-captions PR #149](https://github.com/G-Eskayo/clarity-captions/pull/149)
- Another community project found Whisper WER on 1–3 s EdAcc clips of 59.8% for Jamaican, 25.9% for South Asian and 31.9% for native speakers. Short clips confound this result. — [accent-gap repo, via search summary](https://github.com/resurgances/accent-gap)
- On **Jamaican Patois** (creole, not acrolectal Caribbean English), pre-trained Whisper Large scored 89% WER and fine-tuned Whisper Medium 30%. This comes from Madden et al. 2025, "Towards robust speech recognition for Jamaican Patois music transcription" (arXiv 2507.16834), which built a 42.58 h Patois corpus. They found that more data beats a bigger model for under-represented varieties. — [TRIDENT, arXiv 2512.10741](https://arxiv.org/html/2512.10741)
- TRIDENT (Dec 2025) proposes a Caribbean-accented emergency-call ASR architecture, but **reports no empirical WER on Caribbean calls** ("future work"). — [arXiv 2512.10741](https://arxiv.org/html/2512.10741)
- A 2025 CERJ paper works on Trinidadian English Creole, but it is a translation study (BLEU 59 → 75 after fine-tuning), not an ASR WER evaluation. — [CERJ, doi 10.1108/CERJ-03-2025-0003](https://doi.org/10.1108/CERJ-03-2025-0003)

**AfriSpeech-MultiBench (Intron Health, IJCNLP 2025; independent of the model vendors, but Intron sells its own Sahara model).** Table 3 WER, Afri = AfriSpeech-200 read speech, Diag = AfriSpeech-Dialogue conversational: — [arXiv 2511.14255](https://arxiv.org/html/2511.14255v1)

| Model | Afri | Diag |
|---|---|---|
| Intron-Sahara V2 (commercial, vendor's own) | 11.83 | 12.02 |
| GPT-4o Transcribe | 24.66 | 15.03 |
| Gemini-2.5 Flash | 26.54 | 12.48 |
| Azure Speech | 28.41 | 13.29 |
| AWS Transcribe | 32.77 | 14.02 |
| Google Chirp V3 | 35.03 | 17.53 |
| **Parakeet-tdt-0.6B-v2** | 30.20 | **11.23** |
| Parakeet-tdt-1.1B | 28.45 | 15.14 |
| **Whisper-large-v3** | 26.49 | 13.49 |
| **Distil-Whisper-v3.5** | 27.58 | 11.50 |
| Canary-1B-flash | 29.77 | 48.50 |
| Canary-Qwen-2.5B | 29.87 | 96.64 |
| IBM Granite-3.3-2B | 34.38 | 99.59 |
| Voxtral (Mini 3B) | **20.17** | 68.42 |
| Phi-4 MM-Instruct | 26.48 | 88.91 |
| CrisperWhisper | 63.80 | 72.72 |

  The paper's Table 4 gives some different Diag values (e.g. Whisper-large-v3 at 17.22 instead of 13.49), so the paper is internally inconsistent. — [arXiv 2511.14255](https://arxiv.org/html/2511.14255v1)
- A ranking-only study of Whisper on EdAcc and AfriSpeech-OOD (Jan 2025) places whisper-large-v3 1st on both and large-v3-turbo 2nd on both. distil-large-v3 is 3rd on EdAcc and 7th on AfriSpeech. English-only distil medium.en and small.en rank near the bottom. — [HF blog, "How biased is Whisper?"](https://huggingface.co/blog/Steveeeeeeen/how-biaised-is-whisper)
- **Qwen3-ASR technical report (Jan 29, 2026; vendor-reported, internal test set):** on "Dialog-Accented English" (16 accents) WER was GPT-4o-Transcribe 28.56, Whisper-large-v3 21.30, Qwen3-ASR-0.6B 16.62 and **Qwen3-ASR-1.7B 16.07**. On GigaSpeech: Qwen3-ASR-1.7B 8.45, Whisper-large-v3 9.76, GPT-4o-Transcribe 25.50. The authors ran the baselines themselves. — [Qwen3-ASR report, arXiv 2601.21337](https://arxiv.org/html/2601.21337v1); [GitHub](https://github.com/QwenLM/Qwen3-ASR)
- **Open ASR Leaderboard:** on Nov 2, 2026 it dropped LibriSpeech from the English average and added meetings, earnings calls, accented English and private conversational sets. English WER read Nov 5, 2026:

| Model | English WER |
|---|---|
| Nemotron 3.5 Transcribe (30B MoE, ~4B active) | 6.10 |
| Qwen3-ASR-1.7B | 6.14 |
| Granite Speech 5.0 2B | 6.59 |
| Cohere Transcribe 2B | 6.72 |
| Canary-Qwen-2.5B | 6.83 |
| Parakeet TDT 0.6B v2 | 6.91 |
| Qwen3-ASR-0.6B | 6.99 |
| Parakeet TDT 0.6B v3 | 7.03 |
| Granite Speech 470M CTC | 7.34 |
| Nemotron Speech Streaming 0.6B | 7.37 |
| distil-large-v3.5 | 7.55 |
| Whisper large-v3 | 8.18 |
| Whisper large-v3-turbo | 8.68 |
| Voxtral Mini 4B Realtime | 9.59 |

  No per-accent breakdown was published in this summary. — [Micdrop roundup, Nov 5 / Dec 8, 2026](https://micdrop.dev/blog/top-open-source-speech-to-text-models)
- Another late-Nov 2026 roundup says an ensemble, "Ishiki-ASR-1.0", leads the open entries at 5.02%. A May 2026 snapshot taken before the methodology change listed granite-speech-4.1-2b at 5.33. — [search summary of benchmarklist.com / thinkscribe](https://benchmarklist.com/benchmarks/open_asr_leaderboard/) (not verified directly)
- The Open ASR Leaderboard paper (Oct 2025) describes the leaderboard's methodology. — [arXiv 2510.06961](https://arxiv.org/html/2510.06961v4)
- Appen contributed private English evaluation sets across four regional accents to the leaderboard. — [Appen blog](https://www.appen.com/blog/hugging-face-open-llm-leaderboard)
- On a separate AppTek multi-accent call-center benchmark (2026), Canary-1B averaged 11.2% WER with a 26% relative accent gap, and Parakeet v3 averaged 9.2% with a 48% relative gap. — [arXiv 2604.27543, via search summary](https://arxiv.org/pdf/2604.27543)

### Inferences
- Trinidadian English is phonologically close to other Anglophone Caribbean varieties. Jamaican English on EdAcc is the nearest proxy. On it, Parakeet-family models at about 20% WER clearly beat Apple and Whisper-turbo in the one per-accent run found.
- The models to shortlist for self-hosting, in order:
  1. Parakeet TDT 0.6B v2 (English) or v3.
  2. Whisper large-v3, the full model rather than turbo for accents, or distil-large-v3.5.
  3. Qwen3-ASR-1.7B, whose accent claims are strong but vendor-only.
- The speech-LLM models (Canary-Qwen, Granite, Phi-4, Voxtral 3B) score well on leaderboard averages but fail on accented dialogue in AfriSpeech. The >88% Diag WERs look like long-form failure (truncation or hallucination) as much as accent weakness, so they may do better on short voice-assistant utterances. This is unverified.
- Cloud APIs are not clearly better than the best open models on accented speech in independent tests. GPT-4o-transcribe ≈ Whisper-large-v3 ≈ Parakeet v2 on AfriSpeech.
- A fine-tune on even tens of hours of Trinidadian speech would probably beat any zero-shot model (Madden et al.'s data-over-size finding).

### Gaps
- No Trinidadian-specific ASR WER exists in any source found. EdAcc's per-accent numbers appear only in a figure, and whether EdAcc contains Trinidadian speakers (and how many) was not confirmed.
- No accented-set numbers were found for Kyutai STT, Nemotron 3.5 Transcribe, Granite 5.0, Cohere Transcribe, Voxtral Mini 4B Realtime, Meta Omnilingual ASR, ElevenLabs Scribe, Deepgram Nova-3 or Speechmatics.
- Common Voice accent splits, L2-ARCTIC and CORAAL were not reached within the search budget.
- The per-model accented results of the Hume RW-Voice-EQ Bench (arXiv 2607.14846, Jul 2026) could not be read because the PDF could not be parsed. The leaderboard is at huggingface.co/spaces/HumeAI/asr-leaderboard. Worth checking.

## Q2. How do paid cloud APIs compare for accented English?

### Takeaway
Independent data shows no decisive cloud advantage. The accent-specific cloud claims that exist are vendor-reported.

### Cited Findings
- AfriSpeech-MultiBench (independent of these vendors) puts GPT-4o Transcribe, Gemini 2.5 Flash and Azure at about 13–15% on dialogue and 25–28% on read speech. That is level with Parakeet v2 and Whisper-large-v3. Google Chirp V3 was weaker at 35.03 / 17.53. Deepgram and AssemblyAI were not tested. — [arXiv 2511.14255](https://arxiv.org/html/2511.14255v1)
- The Qwen3-ASR report (vendor) has GPT-4o-Transcribe at 28.56 WER on its internal accented set, worse than Whisper-large-v3 at 21.30. — [arXiv 2601.21337](https://arxiv.org/html/2601.21337v1)
- AssemblyAI publishes an accented-English table (British, French, Indian, Spanish accents; measured Sep and Nov 2026). It is vendor-reported. — [AssemblyAI benchmarks](https://www.assemblyai.com/benchmarks)
- A Coval roundup ranks AssemblyAI Universal 3.6 Pro at 2.0% on accented English and Deepgram Flux at 6.9%. Methodology and independence are unclear. — [Coval](https://www.coval.ai/blog/best-speech-to-text-for-noisy-audio/)
- An academic 2025 study on non-native English found Deepgram fastest with intermediate accuracy, and Speechmatics intermediate on all metrics. — [arXiv 2503.06924](https://arxiv.org/pdf/2503.06924)
- Gladia's benchmark (Mar 2026; Gladia is a competitor) has no accented breakdown. — [Gladia benchmarks](https://www.gladia.io/competitors/benchmarks)

### Inferences
- Speechmatics' reputation for accent coverage is not backed by any independent 2025–26 accented numbers found here. Treat it as marketing until tested.

### Gaps
- No independent Caribbean test exists for Deepgram Nova-3, AssemblyAI Universal, ElevenLabs Scribe, Speechmatics or Chirp 3.
- Pricing was not researched.

## Q3. Serving: streaming, latency, VRAM, stacks, mobile round trip

### Takeaway
For true streaming on one consumer GPU, the options are:
- **Nemotron Speech Streaming 0.6B**: chunked RNNT, about 221 ms after end of speech.
- **Voxtral Mini 4B Realtime**: vLLM `/v1/realtime` WebSocket, about 480 ms default delay, at least 16 GB VRAM in BF16.
- **Kyutai STT 1B**: 0.5 s delay.

Whisper and Parakeet TDT are offline models. For short voice-assistant turns they are usually served as "VAD then transcribe the whole utterance", which is fine because they decode a few seconds of audio in well under a second on a GPU (inference).

### Cited Findings
- **Nemotron Speech Streaming (NVIDIA, 0.6B):** streams with 80 ms–1.12 s chunks and scores 7.37% English WER. Pipecat measured a median of 221 ms after speech ends. Runs on GPU, or on CPU via NeMo-Speech.cpp or sherpa-onnx. NVIDIA Open Model License. — [Micdrop](https://micdrop.dev/blog/top-open-source-speech-to-text-models)
- **Voxtral Mini 4B Realtime (Mistral, Feb 4, 2026, Apache 2.0):** delay configurable from 80 ms to 2.4 s, with 480 ms recommended. FLEURS WER is 8.72% at 480 ms and 12.60% at 160 ms. It had day-0 support in vLLM through a `/v1/realtime` WebSocket API. Sources give the VRAM floor as 16 GB (BF16) in the vLLM recipe and the Red Hat guide, and 24–32 GB in a hardware site's planning figures. One runbook asks why it uses about 35 GB (unverified). The vLLM recipe says the architecture is stable from v0.20.0. — [vLLM recipe](https://recipes.vllm.ai/mistralai/Voxtral-Mini-4B-Realtime-2602); [Red Hat guide](https://developers.redhat.com/articles/2026/02/06/run-voxtral-mini-4b-realtime-vllm-red-hat-ai); [HF model card](https://huggingface.co/api/resolve-cache/models/mistralai/Voxtral-Mini-4B-Realtime-2602/2769294da9567371363522aac9bbcfdd19447add/README.md?download=true&etag=%224d9f2d31a2eb713f08912d0b208669fbeb3446d2%22); [gpu-servers.co.uk](https://gpu-servers.co.uk/models/voxtral-realtime/); [binaryverseai](https://binaryverseai.com/voxtral-mini-4b-local-vllm-v1-realtime-runbook/); [vLLM on X](https://x.com/vllm_project/status/2019106596794814894)
- **Kyutai STT (June 2025, CC BY 4.0):** the 1B model has 0.5 s delay and covers English and French. The 2.6B model has 2.5 s delay and is English only; Kyutai reports 6.4% WER for it under the old leaderboard method. Runs on GPU or MLX. — [Micdrop](https://micdrop.dev/blog/top-open-source-speech-to-text-models)
- **Qwen3-ASR (Apache 2.0):** streams only via vLLM. Streaming raised the 1.7B model's error from 2.69% to 3.33% in Alibaba's tests. The 0.6B model runs on CPU via sherpa-onnx. — [Micdrop](https://micdrop.dev/blog/top-open-source-speech-to-text-models); [Qwen blog](https://qwen.ai/blog?id=qwen3asr)
- **Parakeet TDT 0.6B v2/v3 (CC BY 4.0):** no streaming. Community reports 18–30× real time on a desktop CPU via sherpa-onnx int8. — [Micdrop](https://micdrop.dev/blog/top-open-source-speech-to-text-models). The sherpa-onnx int8 Parakeet v2 build lost only about 0.6 pt WER against FluidAudio's Parakeet v2 on EdAcc (16.3% vs 15.7%). — [clarity-captions PR #149](https://github.com/G-Eskayo/clarity-captions/pull/149)
- **Whisper:** 30 s window, no native streaming. On a MacBook Pro M2 CPU, a 3 s sentence took 3,800 ms with large-v3-turbo. — [Micdrop](https://micdrop.dev/blog/top-open-source-speech-to-text-models)
- **Granite Speech 5.0 2B (Oct 2026, Apache 2.0):** offline, segments up to about 2 min, runs in llama.cpp and mlx-audio. — [Micdrop](https://micdrop.dev/blog/top-open-source-speech-to-text-models)
- **Cohere Transcribe 2B (Mar 2026, Apache 2.0):** offline, the language must be set, no timestamps. sherpa-onnx support. — [Micdrop](https://micdrop.dev/blog/top-open-source-speech-to-text-models)
- **Nemotron 3.5 Transcribe (Oct 28, 2026, OpenMDW-1.1):** offline, needs a datacenter GPU (vLLM or SGLang). Not practical on a consumer GPU. — [Micdrop](https://micdrop.dev/blog/top-open-source-speech-to-text-models)

### Inferences
- Exa already uses sherpa-onnx on device (per project memory). A sherpa-onnx server running Parakeet TDT 0.6B v2 int8 would reuse the same toolchain. It fits in a few GB of VRAM, or even on CPU, next to the llama.cpp servers.
- Granite Speech running inside llama.cpp would match the existing llama.cpp setup, but Granite 3.3 did badly on accented dialogue (above).
- Voxtral Realtime needs a 16 GB+ card to itself, which competes with the LLM for VRAM.
- Mobile-data round trip: Tailscale DERP relays or carrier NAT add network RTT, and uploading compressed audio (Opus at about 16–24 kbps) for a 3 s utterance is only around 10 KB. This sizing is reasoning, not sourced. In practice, network RTT (often 50–200 ms on 4G), plus VAD end-pointing, plus GPU decode of 100–300 ms puts a turn at roughly 0.4–0.8 s after speech ends. Streaming models mostly save the decode portion. Unsourced estimates; measure.

### Gaps
- No measured per-utterance latency or VRAM figures were found for faster-whisper, whisper.cpp, WhisperLive or NeMo/Riva on a specific consumer GPU (e.g. RTX 3060/4070). Kyutai's Rust server and the sherpa-onnx WebSocket server were not verified against their repos within the budget.
- No measured Tailscale-over-mobile-data RTT figures were found.

## Q4. Contextual biasing for names ("Exa", local place names)

### Takeaway
Options by model:
- **Whisper:** `initial_prompt` (only the last ~224 tokens count).
- **NeMo (Parakeet / Canary):** GPU phrase boosting, with per-phrase weights that can be set per utterance.
- **Granite Speech 5.0:** keyword biasing for up to 2,000 terms.

LLM-based ASR (Qwen3-ASR, Voxtral) can take a text context. Its effect on accented names was not measured here.

### Cited Findings
- Whisper `initial_prompt` prepends context to the decoder, but only the last ~224 tokens are used, so later tokens weigh more. — [arXiv 2306.01942](https://arxiv.org/pdf/2306.01942)
- **NeMo GPU-PB phrase boosting** works for CTC, RNN-T/TDT and AED (Canary) models, with greedy or beam decoding. The effective boost is `boosting_tree_alpha × per-phrase alpha`. CTC-WS boosting needs no external LM, while Flashlight boosting works only in lexicon mode. — [NeMo word boosting docs](https://docs.nvidia.com/nemo/speech/latest/asr/asr_customization/word_boosting.html)
- cbias (Dec 2026) is a toolkit for benchmarking contextual biasing. It applies bonuses as a logits processor for Whisper and uses CTC prefix beam search for Parakeet, because NeMo's beam decoder exposes no hook. — [arXiv 2612.12661](https://arxiv.org/pdf/2612.12661)
- Granite Speech 5.0 2B supports keyword biasing for up to 2,000 terms. — [Micdrop](https://micdrop.dev/blog/top-open-source-speech-to-text-models)
- LLM-generated context prompts improved Whisper on domain terms in the "Courtside Edition" study (2026). — [arXiv 2602.18966](https://arxiv.org/pdf/2602.18966)

### Inferences
- The cheapest robust fix for "Exa" and Trinidad place names (e.g. Chaguanas, Arima) is a post-ASR fuzzy or phonetic correction pass against a gazetteer. Because Exa already runs an LLM, an LLM rewrite step with the gazetteer in its prompt is another option. This works with any ASR. (Inference.)

### Gaps
- How faster-whisper's `hotwords` parameter works, and how it compares with `initial_prompt`, was not verified. Canary prompt-based biasing and the context fields of Qwen3-ASR and Voxtral were not verified.

## Q5. Licenses

### Cited Findings
| License | Models |
|---|---|
| CC BY 4.0 | Parakeet TDT 0.6B v2/v3, Canary-Qwen-2.5B, Kyutai STT |
| Apache 2.0 | Whisper large-v3, Voxtral Mini 4B Realtime, Qwen3-ASR, Granite Speech 5.0, Cohere Transcribe, Meta Omnilingual ASR |
| MIT | Whisper large-v3-turbo, distil-large-v3.5, Moonshine (English) |
| NVIDIA Open Model License | Nemotron Speech Streaming |
| OpenMDW-1.1 | Nemotron 3.5 Transcribe |
| CC BY-NC 4.0 (non-commercial) | MMS |
| "Reference and learning only" | SenseVoice Small |

Source for all: [Micdrop](https://micdrop.dev/blog/top-open-source-speech-to-text-models)

The EdAcc dataset is CC-BY-SA. — [EdAcc](https://ar5iv.labs.arxiv.org/html/2303.18110)

### Inferences
- Parakeet, Whisper, Qwen3-ASR, Voxtral and Granite all allow commercial use, so licensing does not block a self-hosted Exa server.

### Gaps
- Phi-4-multimodal (MIT, per general knowledge) and ElevenLabs Scribe terms were not verified.
