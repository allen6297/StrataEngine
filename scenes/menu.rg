## Runs the pause dialog.
##
## Attached to the dialog rather than to each button, so one script owns one
## screen. The `_at` host functions take a path relative to this node, which is
## why the buttons can be watched from here instead of needing a script each.

var clicks: float = 0.0
var open: bool = true

func _process(delta: float):
    ## Resume hides the dialog; Quit just counts, so the demo has two
    ## distinguishable outcomes without ending the process.
    if is_pressed_at("Body/Buttons/Resume"):
        open = false
        set_visible(false)
        print("resume pressed")

    if is_pressed_at("Body/Buttons/Quit"):
        clicks = clicks + 1.0
        print("quit pressed")

    ## Hovering either button reports through the same path form, which is the
    ## other half of what a menu needs: feedback before the click.
    if is_hovered_at("Body/Buttons/Resume"):
        set_text_at("Body/Detail", "Release to resume.")
    else:
        set_text_at("Body/Detail", "The game is waiting.")
