"""Local AmphionLive 1.7B Q&A with CPU inference and optional Windows TTS."""
import argparse
import gc
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import warnings

os.environ.update(HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1",
                  HF_HUB_DISABLE_PROGRESS_BARS="1", TRANSFORMERS_VERBOSITY="error",
                  OPENBLAS_NUM_THREADS="1", TOKENIZERS_PARALLELISM="false")
ROOT = Path(os.environ["LOCALAPPDATA"]) / "BrightForge" / "AmphionLive"
sys.path.insert(0, str(ROOT / "upstream" / "model_serving"))
CKPT = ROOT / "weights" / "amphionlive-1.7b"
ASR = ROOT / "weights" / "nemotron"

import numpy as np
import soundfile as sf
import torch
from torch import nn
from safetensors import safe_open
from amphionlive1 import model as dx
from amphionlive1.checkpoint import resolve_prompt_profile
from amphionlive1.engine import LiveDuplexSession
from amphionlive1.layout import checkpoint_contract, MimoSessionLayout

RATE = 16000
FRAME = 1280
PRIME = 76


def read_audio(path):
    with sf.SoundFile(path) as source:
        if not 0 < source.frames <= source.samplerate * 30:
            raise ValueError("Use a recording up to 30 seconds long.")
        audio = source.read(dtype="float32", always_2d=True).mean(axis=1)
        rate = source.samplerate
    return prepare(audio, rate)


def prepare(audio, rate):
    from math import gcd
    from scipy.signal import resample_poly
    if rate != RATE:
        factor = gcd(rate, RATE)
        audio = resample_poly(audio, RATE // factor, rate // factor)
    if not np.isfinite(audio).all() or np.max(np.abs(audio)) < 0.001:
        raise ValueError("No usable signal.")
    return np.pad(audio, (0, (-len(audio)) % FRAME))


def record(seconds):
    import sounddevice as sd
    rate = int(sd.query_devices(kind='input')['default_samplerate'])
    print(f"Recording for {seconds}s...", flush=True)
    audio = sd.rec(rate * seconds, samplerate=rate, channels=1, dtype='float32',
                   blocking=True)
    print("Recording stopped.", flush=True)
    return prepare(audio[:, 0], rate)


def synthesize(text, destination=None):
    # Pass untrusted model text as data only. Never evaluate it as a command.
    env = dict(os.environ, EXA_REPLY=text, EXA_WAVE=str(destination or ''))
    script = """
    $ErrorActionPreference = 'Stop'
    Add-Type -AssemblyName System.Speech
    $voice = New-Object System.Speech.Synthesis.SpeechSynthesizer
    try {
        if ($env:EXA_WAVE) { $voice.SetOutputToWaveFile($env:EXA_WAVE) }
        $voice.Speak($env:EXA_REPLY)
    } finally { $voice.Dispose() }
    """
    subprocess.run(['powershell.exe', '-NoProfile', '-NonInteractive', '-Command', script],
                   env=env, check=True)


def encode(audio):
    """Process the utterance before loading the language model to bound RAM."""
    from transformers import (NemotronAsrStreamingEncoder,
                              NemotronAsrStreamingEncoderConfig,
                              NemotronAsrStreamingFeatureExtractor)
    cfg = json.loads((ASR / 'config.json').read_text())['encoder_config']
    opts = json.loads((ASR / 'processor_config.json').read_text())['feature_extractor']
    extractor = NemotronAsrStreamingFeatureExtractor(**opts)
    cfg = NemotronAsrStreamingEncoderConfig(**cfg)
    # Use mapped encoder tensors directly. Do not load the RNNT decoder.
    with torch.device('meta'):
        encoder = NemotronAsrStreamingEncoder(cfg)
    with safe_open(ASR / 'model.safetensors', framework='pt') as file:
        weights = {k[8:]: file.get_tensor(k) for k in file.keys() if k.startswith('encoder.')}
    encoder.load_state_dict(weights, assign=True, strict=True)
    # Non-persistent positional frequencies are computed, not in the weights.
    encoder.encode_positions = type(encoder.encode_positions)(cfg)
    encoder.eval()
    padded = np.pad(audio, (FRAME * (PRIME + 1), FRAME * 26))
    features = extractor(padded, sampling_rate=RATE, return_tensors='pt')
    output = encoder(input_features=features.input_features,
                     attention_mask=features.attention_mask,
                     use_cache=False, num_lookahead_tokens=1)
    # Frame f hears block f-1. Repeat settled silence while generating.
    return output.last_hidden_state[0, PRIME:].clone()


class Int8Linear(nn.Module):
    """Per-row symmetric weights and dynamic activation quantization on AVX2."""
    def __init__(self, weight):
        super().__init__()
        self.packed = []
        for block in weight.split(8192):
            chunk = block.float()
            scale = chunk.abs().amax(1).clamp_min_(1e-10).div_(127)
            codes = chunk.div_(scale[:, None]).round_().to(torch.int8)
            values = torch._make_per_channel_quantized_tensor(
                codes, scale, torch.zeros_like(scale, dtype=torch.int64), 0)
            self.packed.append(torch.ops.quantized.linear_prepack(values, None))

    def forward(self, x):
        inputs = x.reshape(-1, x.size(-1)).float().contiguous()
        parts = [torch.ops.quantized.linear_dynamic(inputs, block, True)
                 for block in self.packed]
        result = torch.cat(parts, dim=1) if len(parts) > 1 else parts[0]
        return result.view(*x.shape[:-1], -1)


def quantize(layer):
    for name, child in list(layer.named_children()):
        if isinstance(child, nn.Linear) and child.bias is None:
            setattr(layer, name, Int8Linear(child.weight))
        else:
            quantize(child)


class FrameInput:
    dim = 1024


def load_model():
    tokenizer = dx.load_thinker_tokenizer({}, CKPT)
    thinker = dx.Thinker(str(CKPT), FrameInput())
    dx.load_thinker_weights(thinker, CKPT, {}, 'cpu')
    quantize(thinker.lm)
    # Only the input lookup needs the original BF16 table.
    embed = thinker.lm.get_input_embeddings()
    class FloatLookup(nn.Module):
        def __init__(self):
            super().__init__()
            self.register_buffer('table', embed.weight)
            # LiveDuplexSession uses weight.device/dtype for the audio channel.
            self.register_buffer('weight', torch.empty(0, dtype=torch.float32))

        def forward(self, ids):
            return nn.functional.embedding(ids, self.table).float()

    thinker.lm.set_input_embeddings(FloatLookup())
    for name, param in thinker.lm.named_parameters():
        if param.dtype == torch.bfloat16:
            param.data = param.float()
    heads = dx.read_hf_heads(CKPT / 'heads.safetensors')
    with torch.device('meta'):
        model = dx.AmphionLiveDuplex(
            thinker, None, tokenizer,
            fusion_window=dx.checkpoint_fusion_window(heads),
            yield_audio_config=heads['yield_audio_config'],
            yield_audio_banded=dx.audio_yield_is_banded(heads),
            open_user_norm=dx.checkpoint_open_user_norm(heads))
    for part in ('fusion', 'control_embedding', 'control_head', 'audio_yield_head'):
        if getattr(model, part) is not None:
            getattr(model, part).load_state_dict(heads[part], assign=True)
            getattr(model, part).float()
    model.call_after_reply = True
    model.delay = 1
    model.eval()
    contract, _ = checkpoint_contract(CKPT)
    profile = resolve_prompt_profile(thinker.lm.config, contract)
    layout = MimoSessionLayout(tokenizer, contract, prompt_profile=profile)
    return model, layout


class IncompleteAnswer(RuntimeError):
    """A single turn timed out. The next prompt can reuse the model."""


def answer(model, layout, audio, frames, limit):
    session = LiveDuplexSession(model, layout, offline=True, mode="qa",
                                header_tail=layout.header_ids[1:], decision_with_word=True,
                                speech_delay=1, force_reply_after=0.8)
    session._observe_voice(torch.from_numpy(audio))
    session._observe_voice(torch.zeros(FRAME * (limit + 30)))
    first = None
    start = time.monotonic()
    # Unlike a live stream the file already contains the entire question.
    # Prefill closed listening slots together, including the one-frame lag.
    count = len(audio) // FRAME + 1
    user = model.project_user(frames[:count])[None]
    session._run(torch.zeros_like(user), user, torch.ones(1, count, dtype=torch.bool))
    session.f = count
    session.typed_reply_pending = True
    for index in range(count, count + 28 + limit):
        events = session._step(frames[min(index, len(frames)-1)])
        # Without the GPU Talker there is no playback acknowledgement.
        if session.reply is not None and session.reply['text_finished']:
            events.extend(session.close())
        for event in events:
            if event['type'] == 'reply.started':
                first = index
                print(f"Reply started at frame {index}", file=sys.stderr, flush=True)
            if event['type'] == 'reply.done' and event['text'].strip():
                print(f"Answer computed in {time.monotonic()-start:.1f}s",
                      file=sys.stderr)
                return event['text'].strip()
        if first is None and index > len(audio) // FRAME + 26:
            break
        if first is not None and index - first >= limit:
            break
    raise IncompleteAnswer('No complete answer within the frame limit. Try a shorter question.')


@torch.inference_mode()
def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("wav", type=Path, nargs="*")
    parser.add_argument("--interactive", action="store_true",
                        help="Keep weights loaded and record only after pressing Enter")
    parser.add_argument("--seconds", type=int, default=5, choices=range(1, 31))
    parser.add_argument("--threads", type=int, default=4, choices=range(1, 13))
    parser.add_argument("--limit", type=int, default=120, choices=range(8, 301), metavar="FRAMES")
    output = parser.add_mutually_exclusive_group()
    output.add_argument("--speak", action="store_true")
    output.add_argument("--output", type=Path, help="New WAV file for a single reply")
    args = parser.parse_args()
    if not args.wav and not args.interactive:
        parser.error("Give a WAV file or use --interactive.")
    if args.output and (args.interactive or len(args.wav) != 1 or
                        args.output.suffix.lower() != '.wav' or args.output.exists()):
        parser.error("--output requires one input file and a new .wav destination.")
    warnings.filterwarnings('ignore', message='.*past_key_values.*deprecated.*',
                            category=FutureWarning)
    warnings.filterwarnings('ignore', message=r'torch\.quantize_per_tensor, .*deprecated',
                            category=UserWarning)
    torch.set_num_threads(args.threads)
    torch.set_num_interop_threads(1)
    loaded = None
    while args.wav or args.interactive:
        from_file = bool(args.wav)
        if from_file:
            audio = read_audio(args.wav.pop(0))
        else:
            try:
                action = input(f"Enter to record {args.seconds}s, Q to quit > ").strip().lower()
            except EOFError:
                break
            if action == 'q':
                break
            if action:
                continue
            try:
                audio = record(args.seconds)
            except ValueError as error:
                print(error, file=sys.stderr)
                continue
        start = time.monotonic()
        print("Processing locally...", file=sys.stderr)
        frames = encode(audio)
        print(f"Encoded {len(audio)/RATE:.2f}s in {time.monotonic()-start:.1f}s", file=sys.stderr)
        gc.collect()
        if loaded is None:
            loaded = load_model()
            print(f"Model ready at {time.monotonic()-start:.1f}s", file=sys.stderr)
        try:
            text = answer(*loaded, audio, frames, args.limit)
        except IncompleteAnswer as error:
            if from_file:
                sys.exit(str(error))
            print(error, file=sys.stderr)
            continue
        print(text, flush=True)
        if args.speak or args.output:
            synthesize(text, args.output)


if __name__ == '__main__':
    main()
