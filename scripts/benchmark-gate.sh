#!/bin/zsh
# Measures the on-device voice gate on real speech, on this Mac only:
# how much of the speaker's own speech it loses and how much of another voice it lets through.
#
#   zsh scripts/benchmark-gate.sh SPEECH_DIR [LOCALE] [CLIPS_PER_SPEAKER]
#
# SPEECH_DIR holds one folder per speaker with at least six flac or wav clips. The first 8 seconds of clips
# are for enrollment. After them it needs a clip longer than 3.5 seconds and one more. The benchmark names a
# speaker it skips, and stops when fewer than two are left. LibriSpeech folders
# (https://www.openslr.org/12/) work as they are, and their *.trans.txt files let it count lost words.
# Set SPEAKWAY_VOICE_MODEL to a compiled model outside the app's own copy.
set -euo pipefail
root="${0:A:h:h}"
model="${SPEAKWAY_VOICE_MODEL:-$HOME/Library/Application Support/SpeakWay/Models/saalse--wespeaker-resnet293-lm-coreml/093934abfaf2b6d4d661608c472a7e0423e8b3a8/WeSpeakerResNet293LM.mlmodelc}"
[[ $# -ge 1 && -d "$1" ]] || { print -u2 "usage: zsh scripts/benchmark-gate.sh SPEECH_DIR [LOCALE] [CLIPS_PER_SPEAKER]"; exit 2 }
[[ -d "$model" ]] || { print -u2 "No voice model at $model. Turn on Only my voice once to download it, or set SPEAKWAY_VOICE_MODEL."; exit 2 }
speech="${1:A}"; shift
swift run -c release --package-path "$root/scripts/gate-benchmark" GateBenchmark "$model" "$speech" "$@"
