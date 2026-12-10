# Transcription preservation and recovery

## Measured acoustic limits

On September 14, 2026, using the local INT8 v3 model and macOS Samantha synthetic
speech, four of eight strict audio scenarios passed:

| Scenario | WER | Critical checks |
| --- | ---: | --- |
| List starting at five | 0% | Pass |
| Auth versus off | 14.3% | Fail: auth → off |
| Correction versus choice | 12.5% | Fail: err → air |
| Negations | 0% | Pass |
| Intentional like | 0% | Pass |
| Repeated answers | 100% | Fail: “AAA agrade, agrade” |
| Immediate stop | 0% | Pass |
| Ten-minute session | 26.1% | Fail: substitutions and count errors |

All eight engine runs reported zero queue drops and zero failed inference
segments. These counters establish transport health, **not word accuracy**. The
long sample contains repeated synthetic speech plus pauses and is exactly 600
seconds. A separate sample-conservation test covers uninterrupted ten-minute
input. Human complaint recordings were unavailable; microphone/driver and
real-world recognition accuracy still need recorded evaluation. Failures remain
hard failures in the runner rather than being waived by cleanup or WER thresholds.

Generated WAVs, SHA-256 provenance and the full local report are under
`.build/audio-regression/`. Generation is reproducible through the checked-in
manifest/runner; voice versions may change the waveform and recorded hashes.
