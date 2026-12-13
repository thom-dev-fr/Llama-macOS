# Llama

A macOS menu bar app that runs local models through llama.cpp. This glossary covers the language of its voice features and of its features that work on text in other apps.

## Language

### Dictation

**Dictation**:
Speaking into the Mac so that text lands where the user is typing, in whatever app is in front.
_Avoid_: Voice Mode, Voice Input, speech-to-text

**Transcription**:
Turning recorded speech into the words that were spoken. The words as spoken, as opposed to a Rewrite; never the name of the feature itself.
_Avoid_: Dictation (for this step), recognition

**Dictation Model**:
The installed model the user picked for Dictation, chosen independently of the model they chat with.
_Avoid_: ASR model, voice model, Whisper model

**Live Model**:
A Dictation Model that writes the words while the user is still speaking. A model that only answers once the speech ends is not one, even when it receives the audio as a stream.
_Avoid_: realtime model, streaming model

**Piece**:
A part of a Dictation transcribed on its own, ending where the user paused. A Dictation has no length limit: past what its Dictation Model takes at once, it is transcribed in Pieces, one after another, and its text is theirs put together.
_Avoid_: chunk, segment, part, commit

**Rewrite**:
An optional form of Dictation that cleans up a Transcription -- hesitations gone, corrections applied -- following its own directions, which the user can edit. It happens before the text lands, as part of the Dictation; it is not a Transformation.
_Avoid_: AI mode, enhancement, post-processing, Transformation

**Vocabulary**:
Names and terms the user dictates that a Dictation Model wouldn't know how to spell.
_Avoid_: dictionary, custom words, hotwords

### Transformations

**Transformation**:
A named Prompt, run by the model the user chose for it on text selected in any app; what the model writes replaces the selection once the user applies it.
_Avoid_: profile, preset, action, rewrite, writing tool

**Prompt**:
Everything a Transformation tells the model, written in full by the user, starting from a default one. The selected text is never part of it: the model receives that text on its own, between the Text tags.
_Avoid_: instructions, system prompt, frame, template

**Variable**:
A name in a Prompt, between double braces, replaced by what is only known once the Transformation runs, such as the language of the selected text.
_Avoid_: tag, placeholder, token

**Text tags**:
`<text>` and `</text>`, between which the model receives the selected text.
_Avoid_: delimiters, Variable
