# Transformations reach the selection through a Service, and are applied by pasting

A Transformation is offered on right-click through one macOS Service, "Transform with Llama…", which only receives the selected text (no return type), and through Llama's own global shortcut, which reads the selection with a simulated ⌘C. Both open the same picker near the selection. The result is never sent back as the Service's reply: it waits on a card, and only the user's Apply pastes it over the selection, when the app, field and selected text are still the ones it came from.

## Considered Options

- **Service with a return type** (macOS replaces the selection itself): rejected because the requesting app waits, frozen, until the reply or a timeout, and a local model takes several seconds to tens of seconds; it also replaces without the user seeing the result, so a failed Transformation loses the original text.
- **One generated Quick Action per Transformation in `~/Library/Services`**, so each appears by name in the menu: rejected for now as fragile (files to create, rename and delete, a menu macOS refreshes late); a Service declared in `Info.plist` has a fixed name, hence a single one opening a picker.
- **Writing Tools**: macOS offers no way for another app to add its own tools there.

## Consequences

Applying needs the Accessibility permission, as pasting does. Apps that don't show Services (many Electron apps, Firefox) are reached through the shortcut only. The text goes in and out as plain text: formatting in the selection is lost.
