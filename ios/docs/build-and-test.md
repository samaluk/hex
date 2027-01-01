# Build and test

Part of [Hex for iPhone](../README.md).

Prerequisites: Xcode 26+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.46.0+.

```sh
cd ios
xcodegen generate
xcodebuild test -project HEXMobile.xcodeproj -scheme HEXMobile -destination "id=<SIM_UDID>"
```

The emoji index files are generated and committed: after changing
`scripts/emoji-aliases-en.txt` or the sources, run `scripts/build-emoji-data.py`
(it downloads the pinned Unicode and CLDR files, or reads them from `--sources`).

The cleanup tagger's schema-3 Core ML package (`CleanupTaggerV3.mlpackage`, ~28.5 MB)
is downloaded on demand by the host app (`CleanupV3ModelStore`, release
`model-cleanup-tagger-3`) into `Application Support/models/cleanup-v3/`; neither
`HEX.app` nor `HEXKeyboard.appex` bundles its weights.

Labs › Smart context autocorrect's typing model (`HexTypingLM.mlpackage`) is downloaded
on demand by the host app too (`TypingLMModelStore`, release `ios-typing-lm-v1`), compiled
there, and kept in the App Group's `Application Support/models/typing-lm-v1/` for the
keyboard to load; neither target bundles its weights. The simulator and the tests have no
download: `HEX_TYPING_LM_DIR` (a debug build only) names a folder to load from instead,
holding a compiled `HexTypingLM.mlmodelc`, the release's `tokenizer.json` and
`metadata.json`. With it set (`TEST_RUNNER_HEX_TYPING_LM_DIR` for xcodebuild), the opt-in
tests run against the real model: `CleanupV3Tests` checks the tokenizer against the
trainer's on every case of the exporter's `tokenizer-parity.json`,
`KeyboardRuntimeFixesTests` the model's answers against its `reference.json`, and
`RetroactiveRepairTests` the repair corpus with the model answering. `HEX_TYPING_LM_ZIP`
names the release's own zip (`HexTypingLM-38M-v1-fp16.zip`): `CleanupV3Tests` then puts it
through the installer as a download would be (its size and digest must be the pinned ones),
compiles it, loads it and asks it a word boundary and a clause. `scripts/typing-gate.py`'s
replay types with the switch on when `TEST_RUNNER_HEX_TYPING_GATE_SMART_CONTEXT=1` is set
beside `HEX_TYPING_LM_DIR`.

### Replaying real typing

`TypingReplayTests` runs converted swipe or tap recordings through the live key plane,
Swipe typing or Spatial autocorrect, and spacing. Prefix runner variables with
`TEST_RUNNER_` (`HEX_SWIPE_REPLAY`, `HEX_TAP_REPLAY`, optional `HEX_REPLAY_LIMIT` and
`HEX_REPLAY_OUT`):

```sh
TEST_RUNNER_HEX_SWIPE_REPLAY=/path/swipes.json xcodebuild test \
  -project HEXMobile.xcodeproj -scheme HEXMobile -destination "id=<SIM_UDID>" \
  -only-testing:HEXMobileTests/TypingReplayTests
```

See [`benchmark/typing-replay/README.md`](../benchmark/typing-replay/README.md) for the
JSON schemas, scoring metrics, public datasets, and `convert.py` commands.

### Kirinki Global keyboard experiment

The Swift package is pinned by revision in project.yml and Package.resolved. The app
downloads precompiled Core ML bundles only by explicit request, verifies 135,108,008
bytes and the SHA-256 below before bounded extraction, reconstructs and checks the
embedding, exercises the CPU profile and publishes the folder with a completion marker.
The keyboard never downloads weights. Test with Xcode 27, an isolated iOS 27 simulator,
and the macOS Mónica and Samantha voices. From ios/ with SIM_UDID set:

```sh
F=$(mktemp -d)
curl -fL https://huggingface.co/FeanorLabs/Kirinki-Global/resolve/89ee3f888432076d31830bc5373405cdd62b317a/coreml/kirinki-global-v1-badcb260076e723a.zip -o "$F/global.zip"
echo "badcb260076e723a58c4e72f22c154459ff66406c8f55ce33a70bf4373e16b75  $F/global.zip" | shasum -a 256 -c -
say -v Mónica -o "$F/es.wav" --data-format=LEI16@16000 'Hola, buenos días. ¿Cómo estás?'
say -v Samantha -o "$F/en.wav" --data-format=LEI16@16000 'The blue train arrives tomorrow morning.'
python3 - "$F" <<'PY'
import sys, wave
root = sys.argv[1]
with wave.open(root+'/es.wav') as es, wave.open(root+'/en.wav') as en, wave.open(root+'/mixed.wav','wb') as out:
    out.setparams(es.getparams())
    out.writeframes(es.readframes(24000) + en.readframes(52000))
PY
xcodegen generate
python3 scripts/kirinki-fixtures.py "$F/turns" --edges
TEST_RUNNER_HEX_KIRINKI_FIXTURES="$F" TEST_RUNNER_HEX_KIRINKI_TURNS="$F/turns" xcodebuild test -project HEXMobile.xcodeproj -scheme HEXMobile \
  -destination "id=$SIM_UDID" -parallel-testing-enabled NO \
  -only-testing:HEXMobileTests/KirinkiTests -only-testing:HEXMobileTests/KirinkiStreamTests \
  -only-testing:HEXMobileTests/DictationSSOTTests \
  -only-testing:HEXMobileTests/KeyboardParakeetKillGuardTests -only-testing:HEXMobileTests/KeyboardBridgeTests \
  -only-testing:HEXMobileTests/CohereNanoTranscriptTests
python3 scripts/kirinki-fixtures.py "$F/turns" --score
```

The fixture test compares the completed-file transcript with the same samples
written in 1,024-frame packets while the recognizer runs. `--edges` also moves
trailing silence to the front on four long clips so Stop is close to speech,
and adds eight seconds of silence. Scoring reports word edits and separate
edit counts on the sequences of punctuation marks, names and numbers. The
stream tests need no model. They cover coalesced writes, 16 and 48 kHz input,
exact window boundaries, deferral, silence, abandonment and read failures.

Enable Hex Keyboard and Full Access on the test simulator. Launch Hex with
`--snap-state settings-experiments`, select Kirinki Global and tap Download.
After installation relaunch with `--snap-state hosted-keyboard`, switch to Hex
and wait for the load record. In Debug simulator builds only, copy one synthetic
clip at a time, tap Dictate and check the field and file deletion before repeating.

```sh
G=$(xcrun simctl get_app_container "$SIM_UDID" anomaly.hex.mobile group.anomaly.hex.mobile)
clip="$G/Library/Application Support/SpeechModels/keyboard-fixture.wav"
cp "$F/es.wav" "$clip"  # then en.wav and mixed.wav, one per tap
# For a continuous turn, copy "$F/turns/mixed60.wav" to "$clip" and tap Dictate.
tail "$G/keyboard-capture-probe.log"
```

This simulator shortcut bypasses capture and uses completed-file replay.
It exercises the extension's final transcription, postprocessing, delivery and
deletion. It cannot validate WebKit startup, preview, device memory pressure or
a cold device cache. A tighter guard may reject a simulator with too little
headroom even when a device can run the same recording.

On hardware, use an isolated development app and App Group. Enable the keyboard
with Full Access, select Kirinki in Labs, install the model and use a disposable
field. Try a fresh process and a warm process with preview enabled. Alternate
short Spanish and English sentences with one- and two-minute mixed turns, then
repeat beyond ten turns. Check one insertion per stop, persistence of previous
text, cancellation, and the next turn after a warning. Record actual available
memory, the process footprint and its lifetime peak separately. The simulator
fixture hook is absent on device. See the [device run](verification.md#kirinki-global-experiment)
for the instrumentation and limitations of the reported results.
