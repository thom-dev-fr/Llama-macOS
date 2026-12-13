# Each Transformation owns its whole Prompt

A Transformation is a name, a model and a Prompt the user writes in full: Llama adds nothing to it but the selected text, sent on its own as the user message between `<text>` and `</text>`, and the values of its Variables (`{{language}}` only, for now). A new Transformation starts from a default Prompt that frames its instructions.

## Considered Options

- **One frame shared by every Transformation**, with an `{{instructions}}` Variable and each Transformation keeping only its instructions: one place to edit and improvements to the frame reach every Transformation, but the user never sees the Prompt that's actually sent, and can't change the frame for one Transformation without changing it for all.
- **A shared frame that a Transformation may override**: both models at once, for a choice few users would make.
- **A "The text is a request for the model" toggle** beside the Prompt: rejected, as it would contradict whatever the user wrote; a Prompt says so in a sentence when it needs to.

## Consequences

A better default Prompt only reaches the Transformations created after it, or restored to it; "Restore Default Prompt" gives back the default with empty instructions, since the instructions can't be told apart from the rest of a Prompt the user rewrote. An instruction typed in the picker still runs inside the default Prompt. A misspelled Variable is sent as written, with a warning in the editor.
