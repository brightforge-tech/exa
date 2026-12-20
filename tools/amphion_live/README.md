# AmphionLive on Windows

This local test runner uses the [AmphionLive 1.7B checkpoint](https://huggingface.co/AmphionLive/AmphionLive-1.0-1.7B)
and [Nemotron streaming encoder](https://huggingface.co/nvidia/nemotron-3.5-asr-streaming-0.6b)
to answer a spoken question. Windows System.Speech reads the resulting text aloud.
After setup the runner works offline. It opens no server and has no access
to Exa tools, phone audio or conversation history.

## Try it

From the repository root, run the launcher or double-click `start.cmd`.

```powershell
.\tools\amphion_live\start.cmd
```

Press **Enter** once, then speak during the five-second recording.
Wait for playback to finish before asking the next question.
Type **Q** and press **Enter** to quit. The microphone opens only for a
recording. The runner keeps microphone audio in memory and prints answers
in the terminal. Each question starts a new conversation.

To change the recording length, use 1 to 30 seconds.

```powershell
.\tools\amphion_live\start.cmd --interactive --speak --seconds 8
```

For file input, use short WAV recordings of up to 30 seconds each.
The first command prints replies. The second creates a new WAV file.

```powershell
.\tools\amphion_live\start.cmd first.wav second.wav
.\tools\amphion_live\start.cmd question.wav --output reply.wav
```

## What to expect

The [upstream Linux and CUDA server](https://github.com/AmphionTeam/AmphionLive/blob/main/model_serving/README.md)
reports 13.3 GiB peak GPU memory for the 1.7B model with the NF4 Talker.
The test PC has a 12 GiB RTX 3060. This adaptation uses the CPU, packs
the Thinker's bias-free linear layers as INT8, and uses Windows speech
synthesis in place of the native Talker. It processes a whole recording
before generating a reply. It does not support continuous listening,
interruptions, or model handoffs.

On the Ryzen 5 3600X test machine, a 3.84-second synthetic question took
about 36 seconds to encode, load the model and answer, excluding Python
startup and playback. A 2.16-second second question took about 12 seconds.
The Thinker stays loaded between questions. The encoder reloads per turn
to reduce idle memory. These are two observations, not a latency guarantee.

## Install or verify

With Git, uv, curl.exe and Windows PowerShell available, run this once
on a new Windows x64 machine with AVX2 support. Allow space for about
6.4 GB of weights plus the isolated Python environment and download cache.

```powershell
uv run --no-project --python 3.12 tools/amphion_live/setup.py
```

This installs under `%LOCALAPPDATA%\BrightForge\AmphionLive`.
Running setup again checks the pinned Git revision, package dependencies
and SHA-256 of each weight and configuration file. Setup needs internet
access for missing downloads. Keep upstream and PyTorch versions pinned
because the adapter uses internal session methods and quantization APIs.
