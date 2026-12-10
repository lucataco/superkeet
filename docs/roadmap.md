# Known limitations and roadmap

What Superkeet cannot do today and what is proposed next. Shipped behaviour is described by the code, its tests and the release notes, not here.

## Known limitations

1. **No vision.** The on-device model cannot consume screenshots; computer-use servers work through accessibility/element trees only.
2. **Small context.** 4,096 tokens on macOS 26.0 (8,192 measured on a later system). Tool subsets, projected observations, per-step sessions, and overflow continuation mitigate this but complex free-form UI tasks can still overflow.
3. **Acoustic limits.** With synthetic speech, four of eight strict regression scenarios fail: "auth" → "off", "err" → "air", repeated answers, and long-session substitutions. Real-microphone accuracy has not been formally evaluated.
4. **macOS 26 only for Actions.** Dictation works from macOS 14.
5. **User-installed tooling.** Node, Python, Cua Driver, and MCP servers are not bundled; some request their own macOS permissions attributed to their process.
6. **Not sandboxed / not App Store.** By design.
7. **English-centric grammar.** Lead-ins, verbs, recipes, aliases, and TLD lists are English.
8. **Early actions are irreversible.** A launch dispatched while speaking is never undone even if the final transcript disagrees; it is logged instead.
9. **Ad-hoc local signing re-prompts.** Mitigated by identity auto-selection in `install.sh`; still applies when no identity exists.
10. **Sound-alike resolution can surprise.** Bounded to three edits and the same Soundex key, and never used for early actions, but a wrong sound-alike can still open the wrong app after the transcript.

## Roadmap candidates and open questions

These are **proposed** and unprioritised.

1. **Human-recorded accuracy evaluation.** Record real complaint-style samples and microphone variety; make the strict regression suite pass or document acoustic limits precisely.
2. **Audio retention, replay, and retry.** Deferred so far. Would need an opt-in, encrypted-at-rest archive and a clear retention policy, since nothing but the transcript is kept today.
3. **Cua Driver / computer-use depth.** More native recipes for common in-app steps (menu navigation, field focus) so fewer steps reach the planner; measure by the share of steps handled without the planner.
4. **Undo for actions.** Where a native step has an obvious inverse (⌘Z after `type_text`, ⌘W after ⌘N), offer "undo last action" in the listening session. Open question: how to represent irreversible steps honestly.
5. **Per-app command vocabularies.** Let users add recipes ("in Xcode, 'run' means ⌘R") the same way phrase replacements are app-scoped.
6. **Localisation of the command grammar.** Externalise lead-ins, verbs, recipes, and TLDs.
7. **Second-language dictation.** The engine already transcribes other languages: Parakeet v3 picks the language itself and there is no setting. Replaying six everyday sentences per synthetic macOS voice through parakeet-cli 0.1.14 gave word error rates of 0% for Spanish and Russian, 1.6% for Portuguese, 1.7–6.9% for German, 1.7–15.3% for Italian, 4.1% for Polish, 5.3–7.0% for Dutch, 23.6% for Swedish, and 0–1.7% for English on the same sentences. French was 3.5% with one voice, but three other French voices had short sentences come back empty or written as Polish words, and the same sentences read correctly inside a longer take: the language is chosen per take and cannot be pinned. No human recordings were measured. What is left is in the app, not the engine: filler removal deletes `um`, a word in German and Portuguese; spoken corrections, spoken formatting, the command grammar and Actions Mode recognise English phrases only (other languages pass through them unchanged, covered by a test); there is no way to tell the engine which language to expect.
8. **Intel support.** Not planned; revisit only if the engine ships an x86 build and demand appears.
9. **Open question — approval policy naming.** "Just Do It (YOLO)" is deliberately informal. Confirm this is the intended tone for Settings and onboarding.
10. **Open question — listening session default.** It is on by default. Confirm that users upgrading from 1.8.0 should get the new behaviour automatically or be told once in the HUD.
11. **Open question — telemetry.** None exists and none is proposed. If adoption data is ever wanted, it must be opt-in and aggregate, matching the usage-stats precedent.


