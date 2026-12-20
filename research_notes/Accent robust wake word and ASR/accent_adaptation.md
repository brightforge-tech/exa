# Adapting ASR and wake word to one Trinidadian / Caribbean English speaker

Research done 2026-12-19. About 17 tool calls in total. Most findings come from abstracts and documentation pages; full papers were seldom read, so the numbers should be checked before anyone relies on them.

## Fine-tuning routes and how much speaker data each needs

### Takeaway
Fine-tuning on one person's speech works, and only a few minutes of audio gets most of the benefit. The classic result is Google's Euphonia work: about 5 minutes of a user's audio gave 71% of the total gain, and accented speech improved 35% relative. Of the stacks in this app, icefall zipformer fine-tuning exported to sherpa-onnx is the route that keeps everything on the phone. Whisper and Parakeet fine-tuning only make sense for a server or PC fallback.

### Cited Findings
- Shor et al. (Google, Interspeech 2019), "Personalizing ASR for Dysarthric and Accented Speech with Limited Data". They fine-tuned a pretrained ASR model per user. Tuning only a subset of layers often beat tuning the whole model. About 5 minutes of training audio gave 71% of the total improvement. Relative WER improvement was 35% for accented speech and 62% for dysarthric (ALS) speech. — [arXiv 1907.13511](https://arxiv.org/abs/1907.13511)
- "Enhancing Quantised End-to-End ASR Models via Personalisation" adapted to individual speakers with roughly 6–14 minutes of TED-LIUM 3 audio per speaker. This is from a search snippet; I did not read the full text. — [arXiv 2309.09136](https://arxiv.org/pdf/2309.09136)
- Giaimis et al., SPECOM 2026 (arXiv, Oct 2026). This is LoRA adaptation of Whisper to a single speaker with pathological speech. LoRA on the full attention layers gave the most reliable accuracy and the best time/accuracy trade-off. Medium-length utterances benefited most, while short and long ones stayed hard. The abstract gives no WER numbers. — [arXiv 2610.24572](https://arxiv.org/abs/2610.24572)
- AWS guide: full fine-tuning of Whisper took 24× more GPU-hours than LoRA. — [AWS ML Blog](https://aws.amazon.com/blogs/machine-learning/fine-tune-whisper-models-on-amazon-sagemaker-with-lora)
- MAS-LoRA trains per-accent LoRA experts on Whisper (L2-ARCTIC). It reports significant WER gains over plain LoRA and full fine-tuning when the accent is unknown. — [arXiv 2505.20006](https://ar5iv.labs.arxiv.org/html/2505.20006)
- Parakeet single-speaker example (self-reported hobby project, not peer-reviewed): a full fine-tune of Parakeet TDT 0.6B v2 on one speaker's phone recordings, 20 epochs, LR 3e-5. WER on tech sentences went from 7.53% to 4.01%, and on English from 7.46% to 4.73%. The test set was small (319 clips), and the author warns that the model is tuned to one voice, accent and phone. — [HF: Fritter](https://huggingface.co/danielrosehill/Fritter)
- A 2026 accent-robustness study (British accents, finance assistants) found that fine-tuning Parakeet narrowed the accent gap but barely moved overall WER (16.6% to 16.5%). Nemotron Streaming improved more (18.2% to 16.1%). — [arXiv 2610.06587](https://arxiv.org/pdf/2610.06587)
- NVIDIA's FAQ for its Nemotron speech models puts accent adaptation (for a whole accent, not one speaker) at roughly 100 hours. — [NVIDIA FAQ](https://perspectives.nvidia.com/nemotron-speech/task/faq/how-much-training-data-do-i-need-to-fine-tune-a-multilingual-streaming-asr-model/)
- Accent benchmarking (2022): adding a small amount of in-domain accented data (about 45 h) to supervised fine-tuning cut accented WER from 28.8% to 20.4%, with no loss on the other test sets. — [arXiv 2205.08014](https://arxiv.org/pdf/2205.08014)
- icefall zipformer fine-tuning tutorial. The base model is a LibriSpeech-960h zipformer transducer, fine-tuned on the GigaSpeech small subset. WER went from 20.06 to 13.47 on dev and 19.27 to 13.66 on test (greedy search). The run used `--do-finetune 1 --finetune-ckpt ...`, base LR 0.0045 (about 1/10 of the original, to avoid forgetting the initialization) and 20 epochs. `--use-mux 1` mixes in the original data to keep original-domain accuracy. — [icefall docs](https://k2-fsa.github.io/icefall/recipes/Finetune/from_supervised/finetune_zipformer.html)
- icefall also has an adapter fine-tuning recipe. Adapters are inserted into the encoder layers, so one model can decode both the original and the target domain. — [icefall adapter docs](https://k2-fsa.github.io/icefall/recipes/Finetune/adapter/finetune_adapter.html)
- icefall `export-onnx.py` writes encoder, decoder and joiner ONNX files, which sherpa-onnx loads. The options differ per recipe. — [icefall export docs](https://icefall.readthedocs.io/en/latest/model-export/export-onnx.html)

### Inferences
- **Best fit for Exa:** fine-tune the same streaming zipformer the app ships, on the owner's GPU PC. Use icefall `--do-finetune` (or adapters), a low LR, and mux with general data. Then export with `export-onnx.py` and int8-quantize, so it drops into the current sherpa-onnx setup unchanged. Going by Shor et al., about 5–30 minutes of the user's corrected utterances should give most of the gain. I found no zipformer-specific single-speaker study, so that estimate is an extrapolation.
- Whisper or Parakeet LoRA would mean a different on-device runtime, or a server round-trip. They make most sense as a server-side "second opinion" for low-confidence utterances.
- Mixing in general data (mux) or using adapters matters. Fine-tuning on a few minutes of one voice risks overfitting and forgetting.

### Gaps
- I found no published curve of WER against minutes of data for a single speaker with zipformer or Whisper. The full text of 2610.24572 and 2309.09136 may have one.
- I did not find test-time adaptation papers with Caribbean or accent numbers.
- On-device training of the fine-tune (on the phone itself) was not researched.

## Lighter-weight options without training

### Takeaway
sherpa-onnx hotwords (with `modified_beam_search`) give cheap, per-phrase biasing toward contact and place names with no retraining. The same file format and boost mechanism drive "Hey Exa". LLM generative error correction over N-best lists has shown large relative WER reductions on accented speech. It fits Exa's existing post-recognition correction layer and the local LLM.

### Cited Findings
- sherpa-onnx hotwords work only with transducer models, streaming and non-streaming alike. They require `decoding_method=modified_beam_search`; greedy search is not supported. They are built as an Aho-Corasick graph that boosts partial matches and takes the boost back if the match fails. Phrases go one per line, with an optional per-phrase score (`PHRASE :3.5`) and a global `hotwords-score`. Set `modeling-unit=bpe` and provide a `bpe-vocab` file, exported from `bpe.model` with `export_bpe_vocab.py`. The docs give only qualitative examples, no WER numbers. — [sherpa-onnx hotwords](https://k2-fsa.github.io/sherpa/onnx/hotwords/index.html)
- The sherpa-onnx KWS is open-vocabulary, essentially a tiny ASR with a constrained beam search. Each keyword line carries a boost (`:score`) and a trigger threshold (`#0.x`, between 0 and 1; lower triggers more easily). Keywords are converted to tokens with `sherpa-onnx-cli text2token`. No retraining is needed to add keywords. — [sherpa-onnx KWS](https://k2-fsa.github.io/sherpa/onnx/kws/index.html)
- HyPoradise benchmark: more than 334K pairs of N-best lists and references. Fine-tuned LLM correction can beat the oracle upper bound of reranking, and can recover words that appear in none of the N-best hypotheses. — [arXiv 2309.15701](https://arxiv.org/pdf/2309.15701)
- GenSEC challenge baseline: Whisper first-pass WER about 11.8%, N-best oracle 9.3%, LLaMA-13B correction 8.6%. — [arXiv 2409.09785](https://arxiv.org/pdf/2409.09785)
- A LoRA-experts GER system on accented English reports 67.35% relative WER reduction against Whisper-large-v3. That is a single dataset, so treat it as a best case. — [arXiv 2507.09116](https://www.arxiv.org/abs/2507.09116v2)
- MMGER (multi-modal, multi-granularity GER for accented speech) reports 27.55% relative CER reduction. — [arXiv 2405.03152](https://arxiv.org/pdf/2405.03152.pdf)
- Ma et al. compare zero-shot and fine-tuned LLM correction that uses N-best input and constrained decoding. — [arXiv 2409.09554](https://arxiv.org/html/2409.09554v2)

### Inferences
- **Quick wins:**
  1. Switch the streaming recognizer to `modified_beam_search` and generate a hotwords file from contacts, places and app names, plus the user's frequently corrected words.
  2. Pass the N-best list (not just the 1-best) to the local LLM with a Trinidadian-English-aware prompt: Creole function words, TH-stopping ("dat", "tink"), place names such as Chaguanas, San Fernando and Arima, and the user's own correction pairs as few-shot examples.
  3. Keep the existing deterministic correction pairs as a final cheap layer.
- For "Hey Exa", add accent variants as extra keyword lines (for example, token spellings that match how the user says "Exa"), and tune the boost and threshold on the user's recordings and on negative audio before considering any retraining.
- LLM correction can produce "corrections" that look plausible but are wrong. Constrain it to N-best evidence and the user's lexicon, and fall back when confidence is low.

### Gaps
- I did not verify whether the Android/Kotlin sherpa-onnx API exposes hotwords for the online recognizer (the docs page didn't say), so check the Kotlin `OnlineRecognizerConfig`. I also did not source Whisper `initial_prompt` biasing effects, pronunciation-lexicon approaches, or accent-specific LM shallow fusion with numbers.
- I found no study of LLM post-correction specifically on Caribbean English.

## Caribbean / Trinidadian English speech data and ASR studies

### Takeaway
Very little public Caribbean speech data exists. EdAcc (about 40 h, CC-BY-SA) has Jamaican speakers, and every ASR model it tested did worse on them. The largest Caribbean set, UWI's roughly 28k-clip BBC Caribbean corpus (about 233 h), is private to the client. ICE-Trinidad & Tobago carries non-commercial, no-redistribution terms. Jamaican Patois studies show off-the-shelf Whisper failing badly (89% WER) and fine-tuning helping a lot (30%).

### Cited Findings
- **EdAcc:** about 40 h of dyadic video-call conversations across many English accents, released under CC-BY-SA. Every model tested (Whisper large, an open model and a commercial model) showed a drop in performance on Jamaican, Indonesian, Nigerian and Kenyan English speakers. I did not retrieve the per-accent WER table. — [arXiv 2303.18110](https://arxiv.org/abs/2303.18110); [Edinburgh dataset page](https://www.research.ed.ac.uk/en/datasets/the-edinburgh-international-accents-of-english-corpus/)
- **Caribbean Voices AI Hackathon** (UWI AI Innovation Centre, with Zindi, Nov–Dec 2025): 28,000 manually transcribed 30-second clips from BBC Caribbean, about 233 h by my calculation. The data is listed as "private property of the client", with no open license. Scoring was by WER. The page does not break the data down by island. — [Zindi](https://zindi.world/competitions/caribbean-voices-hackathon)
- **ICE Trinidad and Tobago:** one million words of spoken and written T&T English. The download contains spoken-part transcripts and listenable samples. The licence forbids commercial use and redistribution. Audio availability for training is unclear. — [ICE-T&T download](https://www.uni-muenster.de/ICE/ICE-T_T.html); [project page](https://www.uni-muenster.de/Anglistik/Research/variationlinguistics/research/ICE_TT.html)
- **Jamaican Patois music ASR** (Madden et al., July 2025): more than 40 h (42.58 h) of manually transcribed Patois music, with scaling laws for Whisper. According to the TRIDENT paper's summary, pretrained Whisper Large scored 89% WER and fine-tuned Whisper Medium 30%. The fitted scaling law is WER = 158.06 × M^-0.255 × D^-0.269, meaning domain data helps about as much as model size. Dataset license unclear. — [arXiv 2507.16834](https://arxiv.org/abs/2507.16834); numbers as cited in [arXiv 2512.10741](https://arxiv.org/html/2512.10741)
- **TRIDENT** (Dec 2025; Caribbean-accented emergency triage) uses whisper-medium with LoRA (r=16, α=32, about 0.5% of parameters trained) on the BBC Caribbean hackathon corpus. It reports no WER; validation is listed as future work. It states that no Caribbean emergency speech corpora exist and plans a "VoicefallJA" corpus (100–300 speakers, collection in Q2–Q3 2026). — [arXiv 2512.10741](https://arxiv.org/html/2512.10741)
- **Speech Accent Archive** has a single Trinidad reading sample (St. Augustine, female, 31). That is useful for evaluation flavour but too small for training. — [GMU](https://accent.gmu.edu/places/trinidad/)
- **CHILDES De Lisser corpus:** 62 h of child Jamaican Creole audio and transcripts. — [TalkBank](https://talkbank.org/childes/access/Other/Jamaican/DeLisser.html)
- **Common Voice:** accent labels are free-text self-descriptions, and the corpus is dominated by US, Indian and British English. I found no Caribbean accent category or hour count, so any Caribbean subset would need manual filtering by free-text accent. — [CommonAccent arXiv 2305.18283](https://arxiv.org/pdf/2305.18283)

### Inferences
- For a commercial app, EdAcc (CC-BY-SA; the share-alike terms deserve review for model weights) is the only clearly usable public Caribbean-accented audio I found, and it is mostly Jamaican rather than Trinidadian. The user's own recordings will be the most valuable data by far.
- The BBC Caribbean corpus could be worth a licensing inquiry to the UWI AI Innovation Centre (St. Augustine, Trinidad), since it is the largest relevant set.

### Gaps
- I did not obtain a Trinidad-specific ASR WER study, ICE-Jamaica audio availability, the Common Voice Caribbean hour count, or EdAcc's exact Jamaican WER, and I did not confirm the license of the Madden et al. dataset.

## Synthetic data: TTS and voice conversion

### Takeaway
Commercial Jamaican-accent TTS exists (ElevenLabs Voice Library). I found no confirmed Trinidadian voice, and I could not confirm Azure Caribbean locales. For "Hey Exa", the user's own recordings plus voice cloning of the user is likely more useful than generic "Caribbean" voices.

### Cited Findings
- ElevenLabs advertises several Jamaican-accent voices in its Voice Library, which it says can be used for personal and commercial purposes. These are vendor claims, and there is no Trinidad voice. — [ElevenLabs Jamaican accent](https://elevenlabs.io/text-to-speech/jamaican-accent)
- The Azure language-support page I retrieved was cut off. I could not confirm an en-JM or en-TT voice. — [Microsoft Learn](https://learn.microsoft.com/en-my/AZURE/ai-services/speech-service/language-support)
- "Accent Vector" (2026) proposes controllable accent manipulation in multilingual TTS without accented training data. This could support open-source accent control; I did not read it in detail. — [arXiv 2603.07534](https://arxiv.org/pdf/2603.07534)
- Research on user-defined keyword spotting notes that multi-stage KWS still needs substantial fine-tuning data. A few-shot text-aware adapter approach exists for KWS. — [arXiv 2510.10740](https://arxiv.org/html/2510.10740v1); [arXiv 2412.18142](https://arxiv.org/pdf/2412.18142)
- A third-party wake-word project reports shipping an icefall streaming zipformer KWS (3.49M params, Apache-2.0) fine-tuned on GigaSpeech. That means the upstream icefall KWS recipe (`egs/gigaspeech/KWS`) supports fine-tuning. I did not verify this in the repo. — [soniqo wake-word guide](https://soniqo.audio/guides/wake-word)

### Inferences
- Wake word: record about 20–50 "Hey Exa" samples from the user in different rooms and at different distances, then augment with noise and RIR. Optionally clone the user's voice to synthesize more prosodic variety. Use these first to tune the keyword threshold and boost, and only fine-tune the KWS model if tuning isn't enough. Mixing Jamaican TTS voices adds accent diversity but not Trinidadian specifics.

### Gaps
- Voice conversion augmentation results for accents, open TTS with Trinidad accent control, and Azure Caribbean locales were not verified.

## Collecting the user's data safely and running periodic adaptation

### Takeaway
The literature supports a loop that uses only a few minutes of data. Keep corrected utterances (audio plus the user-edited transcript) on the device with explicit opt-in, and periodically ship a batch to the owner's own PC or server for fine-tuning. Then push back a new int8 ONNX model, and keep it only if it beats the current model on a held-out set of the user's clips.

### Cited Findings
- About 5 minutes of personal audio gives about 71% of the attainable personalization gain, and tuning a layer subset works better than tuning the full model. — [arXiv 1907.13511](https://arxiv.org/abs/1907.13511)
- Mixing original-domain data during fine-tuning (icefall `--use-mux`), or using adapters, keeps general accuracy while adapting. — [icefall fine-tune docs](https://k2-fsa.github.io/icefall/recipes/Finetune/from_supervised/finetune_zipformer.html); [adapter docs](https://k2-fsa.github.io/icefall/recipes/Finetune/adapter/finetune_adapter.html)

### Inferences
- Suggested design (my synthesis; no source covers it end to end):
  1. An opt-in toggle in the speech profile, with clear retention and delete controls.
  2. Store only utterances the user corrected or confirmed, as 16 kHz wav plus text, encrypted at rest, with a cap on total minutes.
  3. Offer an optional guided "read these 50 sentences" enrollment that includes local names and Creole phrases, which is the fastest way to reach 5–10 minutes.
  4. Export manually or over the LAN to the owner's own GPU box, with no third-party cloud. Run the icefall fine-tune (adapter or low LR with mux), export to ONNX, then int8.
  5. Run an A/B gate on held-out user clips before swapping models, and keep the old model for rollback.
  6. Feed frequently corrected words back into the hotwords file and the correction pairs between retrains.

### Gaps
- I found no source on federated or on-device training with sherpa-onnx, and no consent or legal guidance specific to Trinidad & Tobago (for example, its Data Protection Act status). Both need further research.
