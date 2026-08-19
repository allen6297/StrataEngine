# Strata

A Godot-like game engine. 2D and 3D, built-in editor, own scripting language.

> **Status:** early. Nothing here is stable yet.

## | Dependencies

| Library   | Implementation                       |
|-----------|--------------------------------------|
| Zig       | Engine implementation language       |
| SDL 3     | Window, input, GPU — built from source, SDL_GPU |
| zphysics  | 3D physics — Jolt + JoltC bindings   |
| Box2D 3.x | 2D physics — C API, via `@cImport`   |
| dvui      | Editor UI — **temporary**, see below |

RoseGold is the scripting language, developed alongside Strata in its own
repo and pulled in as a `build.zig.zon` dependency. The engine reaches it
through a narrow embedding API, which keeps the boundary honest and lets
RoseGold have users other than Strata.

Scripting is optional at compile time, because a separate project can be
absent, unpushed or mid-rewrite and Strata still has to build:

- default — the pinned dependency, so a fresh clone needs no setup
- `-Drosegold-path=../RoseGold_Zig` — a local checkout instead, so edits
  on either side are picked up without publishing a commit and bumping a
  hash. This is what makes iterating on both at once bearable.
- `-Dscripting=false` — no RoseGold at all

Keep the checkout beside Strata rather than inside it. `build.zig.zon`'s
`.paths` does not respect `.gitignore`, so a clone under `src/` lands in
Strata's own package contents — which is why `.paths` now names the three
source trees individually rather than all of `src`.

**On SDL:** built from source as a Zig package, not linked from the
system. `strata_runtime` is compiled on demand at export time, and a
system SDL would mean needing a matching one installed for every target
you export to — which is the thing the Zig toolchain otherwise makes
unnecessary.

**On dvui:** scaffolding only, and on its `sdl3gpu` backend so the editor
UI and the engine renderer share one graphics API rather than running
SDL_Renderer and SDL_GPU side by side in the same process. Once Strata's own UI nodes can host the
editor, the editor moves onto them and dvui is dropped — maintaining two
UI systems for one product isn't worth it. It is pinned to exactly the
SDL package the engine uses; two different SDL packages would each build
their own libSDL3 and collide at link time.

## | Architecture

Strata uses a **scene tree for authoring, ECS for runtime**.

- **Scene tree** — what you edit and what gets serialized. A node has a
  name, children, and a set of components. Node types (`Sprite2D`,
  `Area2D`, ...) are named component bundles, not classes.
- **ECS** — what runs. On scene load the tree is walked once and each
  node becomes an entity. Systems iterate components directly.

```
Node          ->  Entity + Transform
  Sprite2D    ->  Entity + Transform + Sprite   + Parent(root)
  Area2D      ->  Entity + Transform + Collider + Parent(root)
```

### Entity storage

Sparse sets, EnTT-style: per component type, a sparse index array into a
dense packed array. Single-component iteration is contiguous.
Multi-component queries iterate the smallest dense set and probe the
others, so locality is lost on the join, not on the iteration. If a
specific hot pair earns it later, it gets a grouped/owned view without
changing the storage model.

Archetypes were considered and rejected. Their win arrives at 100k+
entities and a Godot-like engine runs thousands. Against that, every
inspector "Add Component" click is an archetype move, and
`has_component` — which the inspector calls constantly while drawing — is
O(1) in a sparse set and a lookup-plus-scan in archetypes.

Removal is swap-and-pop, so **a dense index is never valid across a frame
boundary; the entity handle is the only stable reference.** That rule is
also what keeps grouped views available later, since a group reorders
dense arrays underneath anything holding an index.

### Transform hierarchy

`Transform2D` and `Transform3D` are separate components over one shared
hierarchy. Parent links, depth, and the cycle rules are about tree shape,
not about matrices, so the tree stays single while propagation becomes one
generic pass instantiated per transform type. A node whose parent holds no
transform of the same type is a root for that type — which makes parenting
a 2D node under a 3D one meaningless rather than ill-defined, and leaves
the editor to disallow it.

Depth bucketing. Each entity stores `depth: u8` in its shared hierarchy
node — not in either transform, which is where it would have gone had
there been only one — and the world keeps a list of entities per depth
level. Propagation runs level 0, then 1, then 2: each entity writes only
its own world transform and reads only its parent's, which was finalized
in the previous level. Within a level the order is irrelevant, so levels
parallelize.

Reparenting recomputes depth for the moved subtree only, and only when
the depth actually changed. Max depth is capped at 64. Reparenting a node
under its own descendant is checked and rejected — it's the crash you hit
in week one of using the editor.

Depth buckets are a separate index, not the storage layout.
Hierarchy-ordered storage is the one option sparse sets rule out, and
it's the one you don't want anyway: every insert becomes an array shift.

Entities carry child links (first-child / next-sibling, plus last-child
and prev-sibling so appending and unlinking are both O(1)) as well as
`Parent`. Recomputing a moved subtree's depth needs downward traversal,
and sibling order is authoring data — it drives the tree view and
serialization order. That ordering is distinct from the depth buckets,
which are deliberately unordered within a level.

The buckets themselves are rebuilt rather than maintained incrementally:
`setParent` keeps `depth` correct, so the index is a flat pass over the
node pool's dense array on the frames where something structural changed.
Incremental bucket maintenance is available later if it ever measures.

### Rules

- The tree owns structure. The ECS owns state.
- Entity IDs are runtime-only and regenerated on every load. Scene files
  never contain them.
- Entity IDs are generational (index + generation), so a freed slot can't
  be mistaken for a live one.
- Structural changes go through a command buffer and apply at frame
  boundaries, never mid-iteration. Under sparse sets that covers
  component add/remove as well as spawn, free, and reparent: removal
  swap-pops the dense array, which would otherwise let a forward iterator
  walk past a live entity.
- `path -> entity` lookup is runtime infrastructure. `NodePath`
  properties resolve to entity handles at load; dynamic lookups use a
  per-scene index keyed by path from the scene root, not by bare name —
  names are unique only among siblings, so a name alone cannot identify a
  node. Only the reverse (`entity -> node`) is editor-only.

## | Component registry

Comptime reflection over each registered component's fields, emitted as a
runtime table. Everything downstream addresses components by string —
`transform2d`, `position` — instead of by Zig type.

One mechanism, four callers: the scene loader writing parsed values into
fields, the saver reading them back, the inspector drawing arbitrary
components without per-type UI, and the RoseGold marshalling boundary.
That last one is why the registry decides whether a component can gain a
field without touching VM code.

A component declares `skip_fields` to keep derived state out of the file.
`Transform2D.world` needs it: propagation rewrites it every frame, so
serializing it would write noise that changes on every save. It also has
no representable field type, which is the point — a field the registry
cannot express must be excluded deliberately rather than by accident.

The saver writes only fields that differ from a freshly-constructed
component, so a scene records what was authored rather than every default
in the engine.

Entity-valued fields are the one thing that cannot travel as a value: a
handle is meaningless in a file. They are written as `path("...")` and go
through separate accessors, which is what forces reference resolution into
its own pass.

## | Scene format

Text, flat, `.tscn`-shaped. One section per node, one line per property:

```
[node type="Sprite2D" name="Player" parent="."]
transform2d/position = (0, 32)
sprite2d/texture = asset("a3f9e2c1")
```

Flat is the whole point. A nested format reindents an entire block when a
subtree moves and git reports it as a large rewrite; here a reparent
changes one line. The parser is an INI variant — a day's work, and Strata
owns the error messages, which matters when someone hand-edits a scene.

The node type name is persisted, not re-derived from the component set.
Re-derivation is ambiguous once bundles overlap, and it loses information
outright: a node can carry components beyond its bundle (a `Script` added
to a `Sprite2D`), so the component set no longer identifies the type.
Bundles are a creation-time template, nothing more. The type name is also
what the tree view and Add Node menu display. One string per node.

Two constraints fall out of addressing nodes by name path:

- Sibling names must be unique. The editor enforces it at create and
  rename time (`Enemy`, `Enemy2`), or paths go ambiguous and scenes stop
  round-tripping.
- Sections are written parent-before-child, so building the tree is a
  single pass. Resolving references is not: a `path("...")` may point at a
  node that appears later in the file, so it happens in a second pass once
  every node exists.

An enum field is written as its variant name (`body_type = "static"`)
rather than an ordinal, so reordering the Zig enum cannot silently change
what an existing scene means, and a name no variant answers to is
reported rather than quietly falling back to the first one.

ZON stays for project config and `.import` sidecars, where the schema is
known. It's a poor fit for scenes: `std.zon`'s runtime API deserializes
into known types, and a scene is heterogeneous nodes with arbitrary
component sets — precisely the schema-unknown case, which would land in a
`Value` tree anyway.

## | Scene instancing

A scene can be used inside another as a prefab. The instancing scene names
the file and what to call it, and everything else comes from the source:

```
[node name="Hero" parent="." instance="scenes/player.tscn"]
transform2d/position = (-180, 140)

[node name="Head" parent="Hero"]
colorrect/color = (0.9, 0.4, 0.4, 1)
```

Three kinds of section fall out of this, distinguished by which attributes
they carry. `type=` creates a node. `instance=` loads another scene and
makes its root this node, renamed. Neither means the section only overrides
properties on a node an instance already created — which is why `type` had
to become optional, and why a section can no longer be assumed to create
anything. A section with both `type` and `instance` is rejected: the type
would have to come from two places.

What makes this worth having is that only overrides are written. Saving an
instanced subtree re-reads the source scene and compares field by field, so
a value the source already sets is not written again. Editing
`player.tscn` then changes every scene that instances it. Without that
comparison the first save would bake the source's current values into the
instancing scene and the link would quietly stop meaning anything — so the
saver takes a scene-source provider, and without one it writes every
non-default field instead. Verbose, but never lossy: reloading gives the
same world either way.

Inside an instance the baseline replaces the default as what "unchanged"
means. A field the instanced scene deliberately set to something
non-default is not an override just for being non-default, and treating it
as one is exactly the mistake that breaks the link.

Cycles are caught by name: the stack of scene files currently open is
passed down, and a path already on it is an error rather than a stack
overflow. Indirect cycles are the case a naive self-check misses, so the
whole stack is checked rather than just the immediate parent. A depth
limit sits behind that as a backstop on the recursion.

Instanced scenes are packed on export, keyed by the path exactly as the
instancing scene wrote it, because that is the string the loader asks the
pack for. The export follows instance references transitively, so the whole
graph reachable from the boot scene ships.

**Known limitation.** Sibling order inside an instance is whatever the
instanced scene says, and a node added locally is appended after it. A
file cannot express "put Hat before the instance's own children", because
reloading rebuilds those first. Godot solves this with an `index`
attribute on the override section; there is a test pinning the current
behaviour so it stays a decision rather than a surprise.

## | Rendering

The renderer builds a **draw list** — a flat array of screen-space quads —
and stops there. Rasterising it belongs to a backend: the editor viewport
submits the list through dvui so it composites with the rest of the UI,
and the runtime will submit the same list through SDL_GPU directly.

That split is what keeps the part worth testing on the engine's side of
the line. Camera maths, the world-to-screen chain and culling are plain
functions over plain data, and none of them need a GPU to check.

The first renderable is `ColorRect`, a solid rectangle centred on its
node. Centred rather than corner-anchored so rotation and scale behave
the way a transform gizmo will imply.

`Sprite2D` is the same quad with a texture and a tint. Leaving its size at
zero draws the texture at its own pixel dimensions, which is what makes a
sprite usable without typing numbers in; that means the draw list needs to
know texture sizes at layout time, so it takes a `TextureSizes` lookup and
each backend supplies its own. A quad carries an `AssetId` rather than a
backend handle, so the list stays free of anything GPU-shaped. The SDL_GPU
pass groups consecutive quads sharing a texture into batches and binds
once per batch; untextured quads sample a 1x1 white texture, which keeps
one pipeline for both. Sampling is nearest in both backends — pixel art
scaled up should look the same in the editor and in the game.

There are now two backends, which is what makes the draw list an
abstraction rather than a detour. The editor viewport submits through
dvui so the scene composites with the UI; `strata_runtime` submits
through the engine's own SDL_GPU pass, with no dvui in the binary.

**Shaders are committed as bytecode.** SDL_GPU takes SPIR-V for Vulkan,
MSL for Metal and DXIL for D3D12, so a `.glsl` in the repo is not enough.
The alternative — a cross-compiler in the build — is a C dependency paid
by everyone on every clean build, to save a step taken only when a shader
changes. `src/engine/render/shaders/compile.sh` regenerates them and
records the toolchain (glslc, spirv-cross, dxc). DXIL is signed;
unsigned DXIL fails D3D12 validation.

## | 3D rendering

Same split as 2D: a flat list of "draw this mesh with this model matrix and
this colour", and a backend that rasterises it. What differs is where the
projection happens. 2D projects to screen space on the CPU, because a quad
is four points and culling wants them anyway; 3D leaves projection to the
vertex shader, because a mesh is thousands of vertices and transforming
them per frame would be the whole cost.

`Mat4` is separate from `Affine3D` rather than replacing it. An affine
transform cannot express a perspective divide, and widening every
transform to 4x4 for the one place that needs it would cost a row of
arithmetic everywhere else. Projection is right-handed onto a zero-to-one
depth range, which is what Vulkan, Metal and D3D all use — the OpenGL
-1..1 convention renders but sorts backwards.

Normals go through the inverse-transpose of the model basis, not the model
matrix. Non-uniform scale otherwise leaves them no longer perpendicular to
the surface, and the lighting goes wrong in a way that reads as a shader
bug rather than a maths one.

Frustum culling tests the eight corners of the unit cube every primitive
fits inside, in clip space rather than after the perspective divide —
dividing by a negative w flips the comparison, so a point behind the
camera tests as if it were in front. An instance is kept unless every
corner is outside the same plane, which keeps a long slab that straddles
the view rather than culling it for having no corner on screen.

Meshes are built-in primitives generated at comptime, not loaded files. A
model importer is its own pipeline — formats, materials, skinning — and
none of it is needed to answer whether the renderer works. A scene of
boxes shows depth, lighting and culling exactly as well as a dragon would.

The 3D pass is its own pipeline rather than the 2D one with a switch: it
needs a depth attachment, back-face culling, and a different vertex
layout, which is most of what a pipeline is. It runs first and clears; the
2D pass then loads and draws over it with no depth test, which is what
makes 2D behave as an overlay rather than fighting the scene for z. A
scene with no meshes skips the pass entirely and never allocates a depth
buffer.

Lighting is one fixed directional light plus ambient and a weak upward
fill. Not a lighting system — enough to make a surface's orientation
readable, which is the difference between a cube and a hexagon.

The editor draws the same scene, by a different route — see below.

## | Runtime

`strata_runtime` is the binary a shipped game runs on: the engine and
nothing else. Export copies it, appends a pack file, and the result is the
game — so it must never pull in the editor or dvui, and the build keeps
them in separate modules to make that structural rather than a matter of
discipline.

    zig build runtime -- scenes/demo.tscn

`--headless` runs the frame loop with no window, and `--screenshot` writes
the last frame. The runtime has no dvui, so that capture renders into an
offscreen target, blits it to the window and downloads it — which is also
why the pixel format is read from the swapchain rather than assumed.

Input can be scripted, so a run nobody is watching still exercises the
paths a person would: `--hold key:from:to` holds a key over a frame range,
`--pointer X:Y` pins the pointer instead of reading the real mouse,
`--press FROM:TO` holds the left button, and `--log-clicks` names each
button as its click completes. Without the pointer override a screenshot of
a hover state is at the mercy of where the mouse happened to be left.

## | Frame

    input -> systems/scripts -> command flush -> hierarchy refresh
          -> transform propagate -> physics -> transform propagate
          -> render

The flush lands after all systems and before propagation. A reparent
queued by a script has to reach the depth index in the same frame;
flushed later, every such change lags by a frame, which is close to
impossible to diagnose from the symptom.

The mutating half of that order is kept free of any window or renderer,
so it can be driven headlessly — by tests now, and by the exported
runtime later.

Physics sits between two propagations, and runs on a fixed tick rather
than the frame interval. Both are explained under Fixed timestep.

## | Editor

Every editor mutation is reversible, and the history is built in from the
editor's first commit rather than retrofitted.

**Nodes carry their own IDs.** Undoing a node's creation destroys its
entity; redoing creates a fresh one with a different handle, since
generational handles exist precisely so the old one stays dead. A history
entry holding a raw entity handle would therefore be stale as soon as an
earlier create or delete is undone and redone. So the history speaks in
session-scoped node IDs, and the ID-to-entity binding is rebuilt whenever
a node comes back. Node IDs are never serialized: scene files address
nodes by path, entity handles are runtime-only.

**Deleting serializes.** A delete writes the subtree out through the scene
format and destroys it; undo re-loads that text under the recorded parent,
at the recorded sibling position, and rebinds the saved IDs to the new
entities. Save and load agree on pre-order traversal, which is what makes
pairing them up sound — and it means undo exercises the same round trip
the file format is already tested against.

Restoring to the *recorded sibling position* is why the hierarchy grew an
ordered insert. Putting a node back under its old parent is not enough if
it lands at the end of a list it used to sit in the middle of; sibling
order is authoring data.

**Panels are docked, not fixed.** Viewport, scene tree, inspector and
output are panels in a dvui dockspace: draggable between sockets,
resizable by their dividers, splittable, tabbable, floatable and
closable. The arrangement is saved to
`editor-layout.zon` on exit and restored on the next run — ZON because it
is config with a known schema, which is the line the format rules already
draw. dvui's own snapshot is a pointer tree that will not serialise, so it
is converted to a flat index-addressed form on the way to disk. That form
also validates on the way back: a dangling index, a cycle, or an active
tab that does not exist is rejected rather than trusted, since the file is
hand-editable.

**The inspector is generic.** It walks the component registry's field
table and picks a widget per field kind, so a component added to the
engine appears in the inspector with no UI work. That is the payoff the
registry was built for, and the same table already drives scene load and
save.

**dvui owns the editor's OS window**, rather than the engine's platform
layer. Its backend does window, event pump and rendering as one piece,
and an `SDL_Window` could not cross the boundary anyway — engine and dvui
each translate SDL's headers into their own distinct types. So the
runtime uses the platform layer, the editor uses dvui, and neither knows
about the other. When Strata's UI nodes take over, only the editor side
is rewritten.

**Reparenting is drag-and-drop.** One gesture expresses both operations
the tree supports: the top and bottom quarters of a row drop as a sibling
before or after it, the middle half drops as a child. That is exactly the
split `setParentBefore` was added for — reordering among siblings needs
the position, not just the parent. A drop is one undo step, and an
illegal one (a node onto its own descendant, or beside the single scene
root) is refused with the tree untouched.

The drop indicator is computed at the end of a frame and drawn on the
next: rows get their rectangles as the tree is walked, so the target is
not known until the walk has finished. A frame of lag is invisible during
a drag.

**Checking the editor without a person at the keyboard.** `--frames N`
bounds a run, `--dump-ui` writes the resolved widget tree as JSON,
`--screenshot PATH` writes a frame, `--open PATH` loads a scene,
`--save-now` injects Ctrl+S, and `--drag FROM TO` replays a real
press/motion/release sequence between two tree rows — which is how the
gesture path gets exercised rather than only the drop arithmetic the unit
tests cover.

The screenshot is taken between rendering and presenting. Reading pixels
back afterwards returns whatever the buffer swap left behind, which is
either the previous frame or nothing at all.

## | Files

A panel showing the project as it is on disk, sharing the left column with
the scene tree as a tab: the two answer different questions about the same
project and are rarely wanted at once.

Scanned on demand, not per frame. Walking a directory tree every frame
would be the most expensive thing the editor does, and a project's files
change on a human timescale — so Refresh is a button, which is honest
about that rather than pretending to be live. Build directories are
skipped by name; `zig-pkg` alone is tens of thousands of files and none of
them belong to the project.

Clicking a script opens it in Script mode without going through a node, so
a script can be read without first hunting for something that uses it.
Clicking a scene opens it.

Opening a scene rebuilds everything derived from the old one, in the order
that keeps references valid: the document forgets its nodes, the hierarchy
and world are replaced empty, and only then is the old scene's arena
released — it owns the strings the destroyed entities were borrowing.
Every piece of editor state naming a node goes too, because a `NodeId`
outliving its scene resolves to nothing at best and to an unrelated node
at worst. Startup takes the same path, so there is one implementation of
"open a scene" rather than one for the first and one for the rest.

A scene with unsaved edits refuses to be replaced. There is no
confirmation dialog yet, and losing work to a single click is the worst
thing an editor can do — so the refusal names both scenes and says to save
first.

Adding the panel does not change a layout that was already saved, since
`editor-layout.zon` wins over the default. It can be added from the Panels
menu, or the file deleted to take the new default.

## | Menus

The toolbar is a menu bar: Project, Scene, Editor, Debug, with undo and
redo as buttons on the right.

A flat row of buttons worked while there were four actions and stopped
when there were a dozen. A row makes everything equally prominent, which
means nothing is, and it has nowhere to put an action used once a week.

Grouped by what an action is about rather than what it does: Project is
the whole thing on disk, Scene is the one open, Editor is the tool itself,
and Debug is what you reach for when something is wrong. Export lives
under Project and writes a signed `.app` into `dist/`, which was
previously only reachable from the command line.

Undo and redo stay as buttons. They are the most used commands in the
editor and their labels carry the history — burying "Undo Set Property"
one click deep would cost more than the space it saves.

## | Modes

A fixed-width sidebar down the left edge chooses what the central panel
shows: the 2D viewport, the 3D viewport, or the selected node's script.

Beside the dockspace rather than inside it, and not resizable. A control
for choosing what the editor is doing should not be something you can
drag to nothing, close by accident, or lose behind a tab. Down the left
rather than across the top because it is a mode, and modes read as a
column of alternatives — it also keeps the toolbar for actions, which are
a different kind of thing. The toolbar does something; the sidebar changes
where you are.

The mode used to be inferred from scene content: a scene with meshes got
the 3D viewport and everything else got 2D. That was right for never
opening a 3D scene into a viewport that cannot show it, and wrong for
everything else — a 2D scene could never be looked at in the 3D view, and
there was nowhere to put a mode that is not a viewport at all. The
inference survives as the starting point when a scene is opened, and the
sidebar owns it from then on.

Script mode is read-only. A real editor wants editing, dirty state, and
telling a running script to reload, each its own problem, and none of them
are needed to answer "what does this node actually do" — which is the
question you have while looking at a scene. Source is cached per path,
because it is asked every frame the view is open and a file read per frame
would be the most expensive thing the editor does for the least reason.

There is no shader mode. The engine has no per-material shader concept, so
one would edit the engine's own GLSL rather than anything belonging to the
scene, which is not what a shader tab in a scene editor means.

## | Viewport editing

Click a node to select it, drag it to move it, and drag the red or green
handle to constrain the move to one axis. Middle or right drag pans; so
does a left drag on empty space, because reserving pan to the middle
button alone makes the viewport feel stuck on a trackpad.

Hit-testing runs against the draw list rather than against the world. The
quads are already in screen space with the camera applied, so picking what
is drawn means there is one projection rather than two that can disagree.
Each quad carries the node that drew it, testing is a cross-product sign
check so a rotated quad picks correctly, and the search runs back to front
so a click hits what the eye sees.

A drag writes straight into the world for live feedback and becomes a
single document edit on release — the original value is put back first, so
what gets recorded is the move that was made rather than a no-op from the
dragged value to itself. Going through the document every motion event
would instead push one undo entry per frame the drag lasted.

Position is driven by where the pointer is, not by accumulated deltas. A
delta chain drifts and loses whatever motion happened while a frame was
busy. The delta is in world space and position is local, so it passes
through the parent's inverse basis; without that, dragging a child of a
rotated or scaled node moves it at the wrong angle and the wrong speed.

Gizmo handles are sized in screen pixels rather than world units, so they
stay usable at any zoom — a gizmo that shrinks to nothing when you zoom
out is useless exactly when you need it.

## | The 3D viewport

The editor shows 3D, but not through the SDL_GPU path the runtime uses.
dvui owns the GPU device in the editor, and borrowing it for a second
pipeline with its own depth attachment is a lot of plumbing for a preview.
So the editor projects and shades triangles on the CPU and hands them to
dvui to fill. A scene of primitives is a few hundred triangles, which is
nothing next to what the UI itself submits every frame.

Shading uses the same formula as the mesh shader, so the editor and the
game agree about what a surface looks like. Visibility is painter's
algorithm — sort back to front, draw in order — with two details that are
easy to get backwards and were:

- View-space z is *negative* in front of the camera, so the farthest
  triangle has the smallest z. Sorting the other way lets distant geometry
  paint over what is in front of it.
- Triangles sort by their farthest vertex, not their centroid. A ground
  plane spans near to far in a single triangle, and its centroid sorts it
  in front of everything standing on it.

It is still painter's algorithm: interpenetrating shapes will sort wrong,
and there is no depth buffer to appeal to. The runtime has real depth
testing; this is for aiming a mouse at something.

Which viewport appears is decided by whether the scene has any mesh, not
by a mode toggle, so a 3D scene never opens into a viewport that cannot
show it.

**Picking.** 2D picking tests screen-space quads because the draw list is
already in screen space. 3D has no such shortcut — the projection happens
on the GPU — so it runs the other way: unproject the cursor into a world
ray and intersect. The ray is built from the camera basis rather than by
inverting the projection, since the basis is already orthonormal and an
inverted projection is easy to get subtly wrong in a way that only shows
off-centre. Intersection is a slab test against the unit cube every
primitive fits inside, in the box's own space. A sphere picked by its
bounding box is slightly generous at the corners; being able to click a
shape beats being able to click precisely past it.

**Moving.** A free drag slides along a plane facing the camera; an axis
drag slides along a plane containing that axis and facing the camera as
much as it can. Dragging along an axis you are looking straight down has
no good answer, and this degrades to "barely moves" rather than "flies
away". Both are the same plane intersection, which is why they share a
code path.

The camera orbits rather than flies. A fly camera is better for walking a
level and worse for everything else an editor does, and it needs movement
keys that would collide with the ones a game is being built around. Zoom
is multiplicative so a step feels the same close up and far away.

## | Text

A glyph is a small picture, so drawing text is drawing textured quads.
There is no text pass; labels go through the ordinary draw list, last, so
they land on top of the scene.

What text needed that sprites did not was a UV rect on `Quad`. Every glyph
lives in one atlas texture, which means one bind and one batch for a page
of text instead of a bind per character — and the same rect is what a
sprite sheet wants, so that gap closed too.

Glyphs rasterise on first use and cache. Pre-baking an ASCII range would
make a game that shows one line pay for ninety-five glyphs, and would not
help a game that shows Japanese at all. The atlas packs with a shelf
allocator: fill a row, start a new one. Wasteful next to a real packer,
and fine for glyphs, which are all about the same height. Running out of
room is an error rather than glyphs quietly landing on top of each other.

Size is fixed per atlas. Scaling a rasterised glyph is how text goes
blurry, so a second size is a second atlas, which is cheap.

Coverage is stored one byte per pixel and expanded to white-with-alpha on
upload. A glyph then takes the colour of the quad it is drawn on, and the
stored image is a quarter the size of the RGBA the GPU wants.

Malformed UTF-8 becomes U+FFFD rather than an error, and a codepoint the
font lacks becomes its `.notdef` box. Text arrives from scene files and
scripts; neither should be able to fail a frame.

`Label` either sits in the world and scrolls with the camera, or anchors
to a screen corner and does not. That is the whole point of an anchor:
pinning a score by moving the node every frame is what it avoids. Text
does not rotate or scale with its transform — text that follows a
transform is a different and much harder feature, and engines that offer
both keep them apart.

The editor draws labels through the same atlas the runtime uses, rather
than through dvui's own fonts, so what the editor shows is what the game
will draw.

## | UI nodes

A `Control` is a rectangle positioned against its parent's rectangle. It
carries **no `Transform2D`** — a UI element *is* a rectangle, and routing
that through a transform would mean decomposing every layout answer back
out of a matrix, while leaving "what does rotating a panel mean" as a
question someone eventually asks. It also means UI never has to agree with
the camera about anything.

Position comes from anchors and offsets. An anchor is a fraction of the
parent's rectangle; an offset is pixels from wherever that fraction landed:

    anchor_min (0,0)  anchor_max (0,0)   fixed box in the top-left corner
    anchor_min (0,0)  anchor_max (1,1)   fills the parent; offsets are insets
    anchor_min (1,0)  anchor_max (1,0)   fixed box pinned to the top-right
    anchor_min (0,1)  anchor_max (1,1)   full-width strip along the bottom

One rule covers pinning, stretching and margins with no mode flag, which is
what makes it worth more than "a position plus a corner to measure it
from". It is also why `offset_max` is measured from `anchor_max` rather
than being a size: a size cannot express "16px in from the right edge". A
window resize moves an anchored control with nothing running per frame.

`Control` draws nothing on its own. `Panel` fills its rectangle,
`TextureRect` puts a picture in it, and `Label` — the same component the
world-space one uses — lays text out inside it. One node can carry all
three; they stack in that order. A label on a control ignores its `anchor`
field, because a control already says where its rectangle is and two
answers to that would only ever disagree.

`Panel` rather than reusing `ColorRect`: that is a world-space quad centred
on its node, which takes its size from itself and scrolls with the camera —
the opposite of both things a UI rectangle does.

**Layout is its own pass, not part of `app.step`.** It needs the viewport
size, and `step` is deliberately free of anything screen-shaped so it can
be driven headlessly. Callers run it just before building the draw list,
which is the only thing downstream of it.

**It walks the tree, not the depth buckets.** Transform propagation goes
level by level because order within a level is irrelevant to it. For UI it
is not: a panel has to be painted before the children sitting on it, and
siblings paint in the order the scene lists them. So the pass is a
pre-order walk and records that order as it goes — which is also the order
the draw list emits, and therefore the order picking searches backwards.
Recovering it afterwards from the component pools is not possible; a sparse
set's dense array is in insertion-and-swap order, not sibling order.

A control whose immediate parent has no `Control` anchors to the screen.
That is the same rule transforms use for a node parented under a different
transform type, and it means a plain `Node` in the middle of a UI subtree
detaches what is below it rather than passing the rectangle through.

Sizes never go negative. An over-inset control collapses where it is rather
than turning inside out and reappearing across its parent, and a collapsed
one emits no quad — an invisible rectangle that still answers a click is
worse than nothing there at all.

### Containers

`VBoxContainer` and `HBoxContainer` are controls that place their own
children instead of letting each solve its anchors. A container takes over
the walk: it hands each child a finished rectangle, and `visit` uses that
in place of `solve`. A container and an anchor are two answers to the same
question, so inside a container the anchors simply do not apply.

They are two components rather than one with an axis field. A node type is
a list of components and cannot set a value, so a single `BoxContainer`
would leave `VBoxContainer` and `HBoxContainer` as the same node under two
names — you would add one and then have to fix it. Both reduce to a `Box`
descriptor and the layout is written once, parameterised by axis.

A child's size along the axis comes from its own offsets, read as a plain
box. That reuses the two fields already there rather than adding a
`min_size` meaning nothing anywhere else, and it keeps the inspector's
numbers saying what the node's size is either way. Across the axis every
child is stretched to fill: a row of buttons that are not the same height
reads as a mistake rather than a choice.

`Control.grow` claims a share of whatever is left over. A weight rather
than a flag, because equal weights splitting evenly and a 2 taking twice a
1 is the same field doing strictly more, and 0 is a good default. When
anything grows the leftover is consumed by definition, which is why
`alignment` — `start`, `centre`, `end` — only has something to place in a
run that does not fill its container.

A hidden child takes no room and leaves no gap. Leaving a hole where one
used to be is never what hiding it meant, and it is the reason pass one
counts `visible` rather than `visible_in_tree`: the child's effective
visibility has not been computed yet at that point, and the authored flag
is the right question anyway.

The pass walks the sibling chain twice — once for the totals, once to hand
out slots — rather than collecting children into a list. Slots cannot be
assigned until the totals are known, and walking a linked list twice is
cheaper than an allocation per container per frame.

**Sizing is top-down only.** A container's own size comes from its anchors
or from its parent container, never from its children, so there is no
shrink-to-fit. Godot gets that from a bottom-up minimum-size pass; adding
one here means a measure phase before the place phase, and every case that
does not need it — a panel filled by a column, a column of fixed rows —
works without it. Worth doing when a popup that hugs its content is the
thing being built, and not before.

### Buttons

`Button` is a control that answers the pointer: three colours — `normal`,
`hover`, `pressed` — and three state flags the pointer pass writes. Three
colours rather than one plus a formula, because "hover is normal lightened
15%" stops holding the moment someone wants a dark button, and it is not a
rule anyone can see in the inspector.

The node type bundles `label`, so a button is one node rather than a node
plus a caption child. Its alignment is left to the author: a bundle names
components and cannot set fields, and `Label` already owns that question.

**Hit-testing runs against the previous frame's rectangles, and that is
deliberate.** The user clicked what was on the screen, which is what the
last frame laid out; testing against rectangles they have not seen yet
misses whenever the UI moved. It also puts the pass before scripts in the
frame, so a script asking "was this clicked" gets an answer from the same
frame rather than the next one:

    poll -> UI pointer -> systems/scripts -> flush -> propagate
         -> UI layout -> render

`clicked` is true for exactly one frame, and only when a press and its
release both landed on the same button. Press, drag away, release is a
cancelled click everywhere else and it is one here too — which is why the
pass remembers which button took the press rather than just testing the
release. Dragging off a held button pops it back to its normal colour,
because the pressed colour is the promise that letting go will activate it;
dragging back on re-presses it. A button hidden mid-press fires nothing.

Occlusion falls out of the paint order for free: `pick` walks the layout
back to front, so a control drawn over a button takes the click, while a
container — always painted before its children — never steals from the
buttons inside it.

**Only the runtime dispatches this.** In the editor you are authoring, so
clicking a button selects its node; buttons draw at their normal colour and
nothing reacts. That is the same line Godot draws, and it is why the editor
needs no part of this beyond rendering.

Driving it without a hand on the mouse: `--pointer X:Y` pins the pointer,
`--press FROM:TO` holds the left button over a frame range, and
`--log-clicks` names each button as its click completes. A screenshot can
show a button *looking* pressed; only the log says the release landed.

**Still missing.** Keyboard focus and tab order, a disabled state, and
scroll containers. Each is its own problem and none of them is needed to
answer whether a button works.

## | Animation

Two things that look unrelated and are the same shape: sprite frames and
property tweens. Something changes over time and then stops or repeats, so
they share a step and a clock.

Driven by frame time, not the physics tick. A tween is a picture, not a
simulation — running it at the fixed rate makes it stutter whenever the
display rate and the tick rate disagree, which is most of the time.
Physics wants determinism and animation wants smoothness, and those pull
in opposite directions.

`AnimatedSprite2D` reads its frames from a grid on one texture rather than
a texture per frame. A bind per frame would undo the batching that makes
2D fast, and the UV rect added for text is exactly what a sheet needs, so
this cost almost nothing. Frame advance is a `while`, not an `if`: a frame
that took longer than several animation frames should skip them, not play
them in slow motion for the next second. A one-shot animation rests on its
last frame rather than snapping back, because an explosion that returns to
frame one reads as a loop.

`Tween2D` moves one property between two values. Targets are a fixed set
rather than a field path resolved through the registry — the registry
could drive any field by name, and that is right for a keyframe system,
but naming the handful of things scenes actually tween keeps this
type-checked and allocation-free. A finished tween clamps to exactly its
destination: a fade that stops at 0.98 alpha leaves something faintly
visible.

## | Tile maps

A level is hundreds or thousands of tiles. As nodes that would be thousands
of entities, thousands of physics bodies, and a scene file nobody can open
— so a tile map is one node holding a grid, and the grid is a property.

The scene format is line-based, so the grid travels as one string,
run-length encoded because a level is mostly runs: empty sky, a floor, a
wall. `12x0` is twelve empties and a bare `3` is one solid. The demo level
is forty by fourteen — 560 tiles — in seventy characters, and the whole
level including its character and camera is six nodes. A base64 blob would
be smaller still and nobody could read or diff it.

Tile zero means empty, so the sheet is addressed from one. That costs the
first cell of every tileset and saves every scene file from carrying a
sentinel.

Rendering works out the visible window in tile coordinates before touching
any cells, so a map a thousand tiles wide costs the same as one that just
fills the screen. Culling per quad instead would make the map's size the
frame cost, which is the thing a tile map exists to avoid — the demo
reports 118 drawn of 560.

Collision is one box per horizontal run of solid tiles, not one per tile. A
floor a hundred tiles wide is one shape, and Box2D takes many shapes on one
body, so a whole level is still one body. Merging vertically as well would
halve the count again on open ground and needs a second pass; worth
revisiting when a profile asks for it.

A tile map's body is forced static when it would otherwise be dynamic. The
shapes are baked in map space and there are usually hundreds of them, so a
dynamic one is never what anyone meant — and dynamic is what the component
defaults to, which made the first version of the demo drop the entire level
through the world. Kinematic is left alone: a moving platform built from
tiles is coherent.

## | Assets

Scanning the project directory mints an ID for anything with a recognised
extension and writes it to a `.import` sidecar next to the file. The
sidecar is the record: a rescan reads it back rather than minting again,
so an ID is assigned once and then survives renames, moves, and rescans.
A sidecar that will not parse is an error rather than a cue to re-mint —
silently issuing a new ID would break every scene already pointing at the
old one, which is the exact failure the sidecar exists to prevent.

IDs are 64-bit and random. Random rather than sequential because two
people adding assets on separate branches must not collide, and hashing
the path would defeat the point by tying the ID back to the location.

Decoding is stb_image, vendored and compiled with `STB_IMAGE_STATIC`
behind a `strata_image_*` wrapper: dvui vendors its own copy, and without
static linkage the two collide at link time. Image bytes are untrusted —
they come from a project directory or a pack — so a bad file returns an
error and the sprite falls back to an untextured quad rather than taking
the process down.

In a pack, assets are keyed by ID, not by path. The project layout is a
development detail; an exported game should not depend on `art/` having
existed. The export walks each scene for `asset(...)` values and packs
only what is referenced, so an unused file costs nothing.

## | Physics

Box2D 3.x for 2D, compiled from source alongside SDL for the same reason:
exporting to a target must not depend on a matching prebuilt library
existing there. It is plain C with handle-based ids rather than pointers,
which suits an ECS — a body id is a small value that lives in a component
without the engine holding a pointer into the solver's arenas.

The components are the scene's account of what should exist; the server
owns what actually does. Bodies are rebuilt from the components, never the
reverse, which is what lets a scene be saved, loaded, or undone without
the solver knowing anything about it. `sync` creates bodies for components
that lack one, so a scene load, an undo, and a script spawning a node all
get the same treatment on the next frame rather than three special cases.

Only the runtime steps the server. The editor deliberately does not: a
scene that simulated while you edited it would drift away from the file on
disk, and every nudge of a node would fight gravity.

Scenes are authored in pixels and Box2D works in metres, so the server
carries a `pixels_per_metre` scale rather than baking one into the
components. The default is 100, which keeps the solver in the range it was
tuned for. Gravity is positive-y because scene y grows downward.

The solver works in world space and components store local space, so a
body's result is pushed back through its parent's inverse. Without that a
body under a moved parent would have the parent's transform applied twice.
That is why `Affine2D` gained an inverse.

## | Fixed timestep

Physics runs on a fixed tick, not the frame interval. A solver fed a
variable dt gives different answers on different machines and behaves
worst exactly when the frame rate is worst — a dropped frame becomes a
body tunnelling through a floor. `Clock` turns however long a frame took
into a whole number of ticks and carries the remainder, so ticks stay in
step with the wall clock without any one of them being longer.

A frame that stalls — a breakpoint, a window drag, a slow load — comes
back owing hundreds of ticks. Running them all makes the next frame stall
too, and the result is a spiral that never recovers, so a ceiling caps
how many one frame may run and the excess is dropped rather than banked.

This is why physics changed the frame order rather than being appended to
it:

    input -> systems/scripts -> command flush -> hierarchy refresh
          -> transform propagate -> physics -> transform propagate
          -> render

Physics sits between two propagations because it reads world transforms
and writes local ones. The second only runs when a server is present and
actually ticked, so a world without physics still propagates once.

## | Input

A game asks "is jump held", not "is the space bar held". Actions are named
and bound to a list of SDL key names, so rebinding, several keys for one
action, and a gamepad later are all changes to a map rather than to
gameplay code.

Looked up by name because that is what a script can say. A comptime enum
would be faster and would rule out typos, but a project could then not add
an action without rebuilding the engine — the wrong trade for something
polled a few dozen times a frame.

Held state is read from the keyboard directly; pressed and released are
derived by comparing against the previous frame. That difference matters:
a jump applied while the key is merely held re-applies every frame the
character is grounded, and the jump reads far higher than its number says.

The keyboard is an interface, not a direct SDL call. Tests substitute a
fake one, and the runtime's `--hold key:from:to` substitutes a scripted one
so a character can be driven without a person at the keyboard. Verifying a
controller by hand is not verifying it.

## | Contacts

Physics was write-only until this: bodies moved and nothing could react.
Box2D buffers begin and end touch events per step, and the entity is
recovered from the body's user data — offset by one, so `Entity.none`
(which is `maxInt(u64)`) lands on null rather than on a valid-looking
handle. Events are reported as entities, because a shape id means nothing
to the rest of the engine.

Contacts accumulate across a frame's ticks and are cleared at the start of
the next frame, not per tick: gameplay wants "did I hit anything this
frame", not one answer per solver substep. A sensor overlap is flagged and
always reports the sensor first, so a trigger volume is distinguishable
from a wall — the `is_sensor` flag was unobservable until then.

Contact and sensor reporting is enabled on every shape. Box2D only reports
a sensor overlap when both the sensor and the visitor have it on, so an
opt-in flag is one nobody sets on the right side and triggers silently
never fire. It costs something in a world with many touching pairs.

"Am I on the floor" is a separate question and is answered from *current*
contact normals rather than from events, because standing still produces
no events at all — an event-only answer says "not on the floor" every
frame after the one you landed on. A downward ray is the other way to ask
and is worse: it misses a body standing on a platform edge, and needs a
length that depends on the shape.

## | Camera and characters

`Camera2D` is a node. The maths type of the same name stays what it was;
the component says "the view follows this node", and the active camera is
built from that node's world transform. Parenting the camera to the player
is then all a following camera needs. A scene without one keeps the
default view rather than rendering nothing.

The character controller is a component plus a plain function, not a
script: it has to work in the default build, which may have no scripting
at all. It sets horizontal velocity rather than applying force — a force
gives a character that accelerates like a crate, which is correct and
awful to play. Coyote time is in from the start because without it a jump
pressed a frame after leaving a ledge is silently dropped, and the
controls read as broken rather than strict.

## | Audio

SDL 3 does the mixing: several `SDL_AudioStream`s bound to one device are
summed by its audio thread. A voice is a stream, playing a sound is
putting bytes into one, and there is no mixer here to get wrong.

WAV only, decoded by SDL's own `SDL_LoadWAV_IO`. Deliberately narrow: it
is already in the library the engine links, and a compressed format means
a vendored decoder plus streaming plus a background thread — worth doing
when there is music to justify it, not before. Sounds are converted to one
fixed format at load rather than per frame, because a stream can only bind
to the device if its source format is known.

Sounds are addressed by `AssetId` like textures, so the same import
pipeline and pack layout cover both.

A machine with no audio device gets a mixer that accepts everything and
plays nothing. Refusing to start because there is no sound card would be
the wrong call, and it has a second benefit: an unbound stream still holds
the data put into it, so playback is observable in a test with no device
at all. Draining a stream by hand is what makes "did it finish" checkable
without waiting in real time.

Tearing down is split from freeing. `SDL_Quit` — which closing the window
calls — frees every audio stream, so anything holding one has to let go
first; `silence()` does that and `deinit()` releases the allocations. The
first version crashed on exit for exactly this reason.

`autoplay` means "start when this node appears", not "play whenever it is
not playing". The distinction is load-bearing: without it a finished sound
restarts on the next frame, `looping` becomes indistinguishable from
`autoplay`, and the queue never drains. That bug shipped past the first
round of tests because none of them let a sound end.

## | Scripting the UI

A `Button` could be clicked and change colour, and nothing in a scene could
react to it: responding meant editing the engine. The same shape as the 3D
renderer being invisible in the editor, or `is_sensor` shipping with no way
to observe the trigger it created.

Eight host functions close it, each in a plain form acting on the script's
own node and an `_at` form taking a node path. Two forms because a UI
script comes in two shapes — attached to the button, or attached to the
panel and watching its buttons — and the second is what keeps a menu in one
script instead of one per control. Paths resolve through the same resolver
the scene format uses for `path("...")`, so a path means the same thing in
a script as in a file.

A path that names nothing reads as "not pressed" rather than faulting. A
typo in a menu should not switch the script off, and a node can
legitimately be missing while a scene is being assembled.

`set_text` needed somewhere to put the string: a label's text is normally
borrowed from the scene arena, which a script cannot write into. The system
keeps one buffer per node and overwrites it, because the obvious arena
would leak a string per frame for something as ordinary as a score.

## | Pack file

One blob holding named entries — scenes and assets now, compiled bytecode
later. Read whole and indexed, so a lookup is a slice rather than a copy.

    magic   "STRATAPK"      8 bytes
    version u32
    count   u32
    entries count * 16      name_offset, name_len, data_offset, data_len
    names   ...
    data    ...

Offsets are relative to the start of the pack rather than the file, which
is what lets the same bytes work either standalone or appended to a copy
of the runtime.

A `boot` entry names the scene to start, so the runtime never has to guess
which of several scenes is the entry point.

Everything treating a pack as untrusted is deliberate. A truncated
download or a failed export is a normal thing to meet, so bad offsets,
impossible lengths and future versions are errors rather than
out-of-bounds reads. Distinguishing "no pack appended" from "a pack, but
broken" matters too: a bare runtime's last 8 bytes are arbitrary, so the
trailer is only believed when the magic is actually there.

## | Scripting

RoseGold attaches as a `Script` component. A script system iterates
entities with scripts and calls into the VM.

Scripts can read and write components on their own entity, spawn, and
query. They do not get the whole engine.

Scripting needs the embedding API working, not the language finished.
`create VM -> load bytecode -> call function -> read/write host struct`
comes before syntax settles.

**Each entity gets its own VM Session.** A Session owns its module globals,
and those globals *are* the script instance's state — two nodes running
the same script need separate ones.

**A script reaches the engine only through host functions**, and the host
context is bound to one entity. So a script can move itself and nothing
else; widening that is a deliberate act of adding a host function rather
than an accident of exposure. The surface today:

| Area | Functions |
|------|-----------|
| Transform | `get_x` `get_y` `set_pos` `translate` `get_rotation` `set_rotation` `rotate` `get_scale_x` `get_scale_y` `set_scale` |
| World transform | `get_world_x` `get_world_y` — read-only, since it is derived and the next propagation would overwrite a write |
| Identity | `get_name` |
| Appearance | `get_size_x` `get_size_y` `set_size` `set_color` |
| Input | `is_key_down("Left")`, by SDL key name. Held state, not this frame's presses |
| Lifetime | `destroy_self` |

`destroy_self` queues rather than destroys. The system is walking the
script pool when it runs, and destroying an entity swap-pops that pool
underneath the walk — so it goes through the command buffer like every
other structural change, and without one the function fails rather than
corrupting. Instances whose entity has gone are dropped at the start of
the next step, however it died.

A script's `print` goes to the same reporter its errors do, but on a
separate channel: output is not failure and must not read like it.

Scripts run as a system — before the command flush and before transforms
are recomputed — so a node a script moves this frame is drawn there this
frame.

A script that fails to compile or faults at runtime is switched off rather
than retried: the same error sixty times a second is noise, and a
half-broken script mutating the world is worse than one that stopped.
Errors go to a reporter, not stderr, because they belong in front of
whoever is editing the script.

The shape of that boundary is set by marshalling rather than lifecycle.
Turning a RoseGold value into a component field needs a type registry on
the engine side for the VM to interrogate — the same one the scene format
and inspector use, described above.

RoseGold stays a separate repository, and not only out of habit: it is a
language with its own CLI, language server, debug adapter and formatter.
Folding it in would make this repository ship an LSP for a general-purpose
language, put a `rosegold` binary in the engine's build, and mean anyone
wanting the language had to clone a game engine. The separation is also
what keeps `script.zig` talking to it through `vm.Session` and `parser` and
nothing else — in-tree there would be nothing stopping the engine reaching
into VM internals, and the language would quietly stop standing alone.

What separation cost was a workflow, and that is fixed rather than
tolerated. A checkout at `../RoseGold_Zig` is used automatically in
preference to the pin, because anyone with the language beside the engine
is working on both and wants the source rather than last week's tarball;
`-Drosegold-pinned` says otherwise for a release, and a clean clone has no
sibling so it takes the pin without being asked. A linked RoseGold that
does not expose its embedding API now prints a banner at build time, since
the previous single line of startup output and a silently skipped test
count let exactly that state persist for weeks. And `zig build
repin-rosegold` replaces fetching, copying a hash and editing two lines of
ZON by hand, which is how a pin ends up naming a commit older than the
thing it was bumped for.

Scripting has three states, and the engine reports which one it is in
rather than failing: `absent` (not linked), `no_embedding_api` (linked,
but an older RoseGold whose module root does not expose `vm` and
`parser`), and `ready`. The middle one exists because a separate project
on its own cadence will sometimes be behind what the engine wants.

## | 3D physics, not yet built

This file used to say the two servers sat behind a shared interface from
the first line of physics code. They do not: `Server2D` exists and speaks
Box2D directly. Writing an interface with one implementation would have
been guessing at what the second one needs, and 2D and 3D differ in more
than the number of axes — `Server2D` takes a `pixels_per_metre` scale that
means nothing in 3D, and pushes results back through a 2D affine inverse.
The shared surface, if there is one, is worth extracting once `Server3D`
exists to argue with.

What does hold is that the interface must speak Strata's own types
(`Vec3`, `Entity`). If Jolt's types reach past the boundary, the 2D/3D
symmetry breaks and the backend stops being replaceable.

3D goes through zphysics, which ships Zig bindings plus JoltC as a Zig
build package, with `use_double_precision` and
`enable_cross_platform_determinism` options. Jolt's C++ surface is far too
large to hand-wrap, and JoltC is already maintained across the Rust, C#,
and Zig ecosystems. Box2D 3.x is a C API and needed no wrapper at all,
which is why the 2D side has none.

Jolt identifies bodies by `BodyID` and hands them back in contact
callbacks, so the runtime keeps `BodyID -> Entity` alongside its name
map — the same problem as node/entity, solved the same way. The 2D side
already does the smaller version of this: a body id packed into a u64 on
the component, so the component stays plain data with no C type in its
layout.

## | Design decisions

**Scope** — 2D and 3D. Separate renderers, separate physics servers,
shared scene tree and ECS. 2D physics is Box2D 3.x and is in; 3D is
zphysics and is not.

**Editor** — built in (`strata --editor`). Written in Zig, but on top of
Strata's own scene tree and UI nodes, so the editor dogfoods the engine.
RoseGold is for editor plugins, not for the editor itself.

**Assets** — referenced by stable ID, not by path. Each imported asset
gets a `.import` sidecar holding its ID, so files can be moved and
renamed without breaking scenes.

**UI** — engine UI nodes for in-game UI, separate from the editor's
concerns: anchoring, controller focus, per-project theming.

**Export** — a prebuilt `strata_runtime` binary plus a pack file holding
scenes, assets, and compiled RoseGold bytecode. Single-file export
appends the pack to a copy of the runtime and writes the offset in the
trailing 8 bytes; at startup the runtime seeks `EOF-8`, and falls back to
a `game.pck` beside the executable.

Re-signing after appending does not work on macOS, contrary to what this
file used to say. `codesign` rejects an appended Mach-O outright — "main
executable failed strict validation" — because the trailing bytes sit
outside what the format describes. The binary still runs locally, so
single-file export reports the refusal rather than failing.

So macOS gets a second format: `--bundle` writes a `.app` with the runtime
copied **unmodified** into `Contents/MacOS` and the pack in
`Contents/Resources/game.pck`. Nothing is appended, so the bundle signs
and passes `codesign --verify --strict`. That is the distributable form on
macOS; the single file is for handing someone a build quickly.

The runtime looks in three places, in order: appended to itself, `game.pck`
beside it, then `../Resources/game.pck`. The third is what makes the
bundle work without the runtime knowing anything about bundles.

Zig cross-compiles anywhere from anywhere, so the runtime is built on
demand at export time. No downloadable export templates.

## | Build order

1. Entity storage
2. Transform hierarchy
3. Scene load (tree -> entities)
4. App shell (window, frame loop) and the editor's undo history
5. Editor tree + inspector
6. Scripting

Steps 1-5 are in. The editor opens and saves scenes, edits properties
through a registry-driven inspector, and every change is undoable.

Transform hierarchy comes before the editor. Depth bucketing keeps it out
of the storage layout, so it can no longer force entity storage to
change, but it's still what exercises the command buffer and the child
links hardest — and the editor's tree view sits directly on top of it.

## | Known hard parts

- **Reparenting** — settled in shape (depth buckets, subtree recompute,
  cycle check), but it's still where ordering, child links, and the
  command buffer all have to agree at once.
- **Runtime spawns** — entities created from script have no node.
  Whether the editor shows them is an open question.
- **Instanced scenes with property overrides** — deferred. v1 inlines.

## | Non-goals

- Consoles (v0)
- Visual scripting (shaders only v2)
- Networking (v1)
- Web export (v1)
