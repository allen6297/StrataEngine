## Bounces the node it is attached to.
##
## Deliberately does not touch the sprite's frames: the engine animates those,
## and this only moves the node. The two run side by side, which is the point —
## a script should not have to know how a sprite is drawn to move it.

var elapsed: float = 0.0
var origin_x: float = 0.0
var origin_y: float = 0.0
var started: bool = false

## Seconds per bounce, and how high it goes.
var period: float = 0.9
var height: float = 180.0
var speed: float = 260.0

func _process(delta: float):
    if not started:
        origin_x = get_x()
        origin_y = get_y()
        started = true
        print("bounce.rg driving", get_name())

    elapsed = elapsed + delta

    ## Arrow keys steer, so the demo is something you can play with rather
    ## than only watch.
    if is_key_down("Left"):
        origin_x = origin_x - speed * delta
    if is_key_down("Right"):
        origin_x = origin_x + speed * delta

    ## A parabola over each period: 0 at both ends, 1 in the middle. The
    ## stdlib has floor but no trigonometry, and a parabola is what a bounce
    ## actually is anyway.
    var phase: float = elapsed / period
    phase = phase - floor(phase)

    var t: float = phase * 2.0 - 1.0
    var lift: float = 1.0 - t * t

    ## Screen y grows downward, so rising means subtracting.
    set_pos(origin_x, origin_y - lift * height)

    ## Squashes on landing and stretches at the top, which reads as weight.
    set_scale(1.0 + lift * 0.15, 1.0 - lift * 0.15 + 0.15)
