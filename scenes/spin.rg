## Drives the node it is attached to.
##
## A script reaches the engine only through host functions, and the host
## context is bound to one entity — so this moves itself and nothing else.

var elapsed: float = 0.0
var start_x: float = 0.0
var start_y: float = 0.0
var started: bool = false

func _process(delta: float):
    if not started:
        start_x = get_x()
        start_y = get_y()
        started = true
        print("spin.rg attached to", get_name())

    elapsed = elapsed + delta
    set_rotation(elapsed * 2.0)

    ## A triangle wave: the stdlib has floor but no sin, and this is enough to
    ## show the script driving the transform every frame.
    var phase: float = elapsed - floor(elapsed)
    var bob: float = phase * 2.0 - 1.0

    ## Arrow keys nudge it, so the scene is something you can poke at.
    if is_key_down("Left"):
        start_x = start_x - 200.0 * delta
    if is_key_down("Right"):
        start_x = start_x + 200.0 * delta

    set_pos(start_x, start_y + bob * 40.0)

    ## Colour tracks the bob, which shows a second component being written.
    set_color(0.9, 0.45 + bob * 0.3, 0.3)
