# Llama

A macOS menu bar app that runs local models through llama.cpp. This glossary covers the language of its features that work on text in other apps.

## Language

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
