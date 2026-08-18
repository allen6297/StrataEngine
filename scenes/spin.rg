## Spins the node it is attached to, and bobs it up and down.
##
## A script reaches the engine only through host functions, and the host
## context is bound to one entity — so this moves itself and nothing else.

var elapsed: float = 0.0
var start_y: float = 0.0
var started: bool = false

func _process(delta: float):
    if not started:
        start_y = get_y()
        started = true

    elapsed = elapsed + delta
    set_rotation(elapsed * 2.0)

    ## A triangle wave: the stdlib has floor but no sin, and this is enough to
    ## show the script driving the transform every frame.
    var phase: float = elapsed - floor(elapsed)
    var bob: float = phase * 2.0 - 1.0
    set_pos(get_x(), start_y + bob * 40.0)
