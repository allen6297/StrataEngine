//! Sound playback.
//!
//! SDL 3 mixes for us: several `SDL_AudioStream`s bound to one device are
//! summed by the audio thread. So a voice is a stream, playing a sound is
//! putting its bytes into one, and there is no mixer here to get wrong.
//!
//! Decoding is SDL's `SDL_LoadWAV_IO`. WAV only for now, deliberately: it is
//! already in the library the engine links, and a compressed format is a
//! vendored decoder plus streaming plus a background thread — worth doing when
//! there is music to justify it, not before.
//!
//! Sounds are addressed by `AssetId` like textures, so the same import
//! pipeline and the same pack layout cover both.

const std = @import("std");
const Allocator = std.mem.Allocator;

const assets = @import("assets.zig");
const ecs = @import("ecs.zig");
const platform = @import("platform.zig");

const c = platform.c;
const AssetId = assets.AssetId;
const Entity = ecs.Entity;
const World = ecs.World;

pub const Error = error{
    DeviceUnavailable,
    DecodeFailed,
};

/// Plays a sound asset.
///
/// A node rather than a fire-and-forget call so a sound can be positioned in
/// the tree, saved with the scene, and stopped by deleting the node — the same
/// handles every other component gets.
pub const AudioStreamPlayer = struct {
    pub const component_name = "audioplayer";
    /// Both are the mixer's business and mean nothing in a scene file.
    pub const skip_fields = .{ "voice", "started" };

    stream: AssetId = .none,
    /// Linear gain. 1 is the recorded level.
    volume: f32 = 1,
    /// Start on the first frame this node exists. What a sound effect placed
    /// in a scene almost always wants.
    autoplay: bool = true,
    looping: bool = false,

    /// Index into the mixer's voice table, plus one. Zero means silent.
    voice: u32 = 0,
    /// Whether autoplay has already fired. Without this, a sound that
    /// finishes is immediately started again — `autoplay` would mean "play
    /// forever" and `looping` would be indistinguishable from it.
    started: bool = false,
};

/// Decoded PCM, in the device's format.
const Sound = struct {
    samples: []u8,
    spec: c.SDL_AudioSpec,

    fn deinit(self: *Sound) void {
        c.SDL_free(self.samples.ptr);
        self.* = undefined;
    }
};

const Voice = struct {
    stream: ?*c.SDL_AudioStream = null,
    /// Which sound is playing, so a loop knows what to re-queue.
    sound: AssetId = .none,
    looping: bool = false,
    /// False once the sound has drained and will not be re-queued.
    active: bool = false,
};

/// Opens the audio device and owns the loaded sounds and playing voices.
///
/// Optional at runtime: a machine with no audio device, or a headless run,
/// gets a mixer that accepts everything and plays nothing. Refusing to start
/// because there is no sound card would be the wrong call for a game engine.
pub const Mixer = struct {
    gpa: Allocator,
    device: c.SDL_AudioDeviceID = 0,
    sounds: std.AutoHashMapUnmanaged(AssetId, Sound) = .empty,
    /// Assets that would not decode. Remembered so a broken file is reported
    /// once rather than every frame.
    failed: std.AutoHashMapUnmanaged(AssetId, void) = .empty,
    voices: std.ArrayList(Voice) = .empty,

    /// The format every sound is converted to on load. Fixed rather than
    /// negotiated, because a stream can be bound to the device only if its
    /// source format is known, and converting once at load beats converting
    /// every frame.
    pub const format: c.SDL_AudioSpec = .{
        .format = c.SDL_AUDIO_F32,
        .channels = 2,
        .freq = 48000,
    };

    pub fn init(gpa: Allocator) Mixer {
        return .{ .gpa = gpa };
    }

    /// Opens the default output device. Silence is a valid outcome.
    pub fn open(self: *Mixer) void {
        if (!c.SDL_InitSubSystem(c.SDL_INIT_AUDIO)) return;
        self.device = c.SDL_OpenAudioDevice(c.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &format);
        if (self.device != 0) _ = c.SDL_ResumeAudioDevice(self.device);
    }

    /// Releases everything SDL owns, leaving the allocations for `deinit`.
    ///
    /// Split out because `SDL_Quit` frees audio streams, so anything holding
    /// one has to let go before the window closes. Calling it twice is fine,
    /// which matters when the tear-down order is a defer rather than a plan.
    pub fn silence(self: *Mixer) void {
        for (self.voices.items) |*slot| {
            if (slot.stream) |stream| c.SDL_DestroyAudioStream(stream);
            slot.stream = null;
            slot.active = false;
        }
        if (self.device != 0) {
            c.SDL_CloseAudioDevice(self.device);
            self.device = 0;
        }
    }

    pub fn deinit(self: *Mixer) void {
        self.silence();
        self.voices.deinit(self.gpa);

        var it = self.sounds.valueIterator();
        while (it.next()) |sound| sound.deinit();
        self.sounds.deinit(self.gpa);
        self.failed.deinit(self.gpa);
        self.* = undefined;
    }

    /// Whether there is a device to play through. Everything works either way;
    /// this is for reporting, not for branching around.
    pub fn isOpen(self: *const Mixer) bool {
        return self.device != 0;
    }

    /// Decodes and keeps a sound, converting it to the mixer's format.
    ///
    /// Bytes are untrusted, so a file that will not decode is an error rather
    /// than a trap.
    pub fn load(self: *Mixer, id: AssetId, bytes: []const u8) Error!void {
        if (self.sounds.contains(id)) return;

        const io = c.SDL_IOFromConstMem(bytes.ptr, bytes.len) orelse return error.DecodeFailed;
        var spec: c.SDL_AudioSpec = undefined;
        var buffer: [*c]u8 = null;
        var length: u32 = 0;
        // The `true` closes the IO stream for us, including on failure.
        if (!c.SDL_LoadWAV_IO(io, true, &spec, &buffer, &length)) return error.DecodeFailed;

        var samples = buffer[0..length];
        var owned_spec = spec;

        // Converted once, here, rather than on every frame it plays.
        if (spec.format != format.format or spec.channels != format.channels or spec.freq != format.freq) {
            var converted: [*c]u8 = null;
            var converted_length: c_int = 0;
            const ok = c.SDL_ConvertAudioSamples(
                &spec,
                samples.ptr,
                @intCast(length),
                @constCast(&format),
                &converted,
                &converted_length,
            );
            c.SDL_free(samples.ptr);
            if (!ok) return error.DecodeFailed;
            samples = converted[0..@intCast(converted_length)];
            owned_spec = format;
        }

        self.sounds.put(self.gpa, id, .{ .samples = samples, .spec = owned_spec }) catch {
            c.SDL_free(samples.ptr);
            return error.DecodeFailed;
        };
    }

    /// Starts `id` playing and returns its voice handle, or zero when it
    /// cannot be played.
    pub fn play(self: *Mixer, id: AssetId, volume: f32, looping: bool) u32 {
        const sound = self.sounds.getPtr(id) orelse return 0;

        const index = self.freeVoice() orelse return 0;
        const slot = &self.voices.items[index];

        if (slot.stream == null) {
            slot.stream = c.SDL_CreateAudioStream(&format, &format);
            if (slot.stream == null) return 0;
            // Without a device the stream still accepts and holds data, which
            // is what makes a silent run testable.
            if (self.device != 0) _ = c.SDL_BindAudioStream(self.device, slot.stream);
        }

        _ = c.SDL_ClearAudioStream(slot.stream);
        _ = c.SDL_SetAudioStreamGain(slot.stream, volume);
        if (!c.SDL_PutAudioStreamData(slot.stream, sound.samples.ptr, @intCast(sound.samples.len))) {
            return 0;
        }

        slot.sound = id;
        slot.looping = looping;
        slot.active = true;
        return @intCast(index + 1);
    }

    pub fn stop(self: *Mixer, handle: u32) void {
        const slot = self.voiceAt(handle) orelse return;
        if (slot.stream) |stream| _ = c.SDL_ClearAudioStream(stream);
        slot.active = false;
        slot.sound = .none;
    }

    pub fn isPlaying(self: *const Mixer, handle: u32) bool {
        if (handle == 0 or handle > self.voices.items.len) return false;
        return self.voices.items[handle - 1].active;
    }

    /// Bytes still waiting to be played on this voice. Exposed because it is
    /// the only way to observe playback without listening to it.
    pub fn queued(self: *const Mixer, handle: u32) usize {
        if (handle == 0 or handle > self.voices.items.len) return 0;
        const stream = self.voices.items[handle - 1].stream orelse return 0;
        const available = c.SDL_GetAudioStreamAvailable(stream);
        return if (available < 0) 0 else @intCast(available);
    }

    pub fn setVolume(self: *Mixer, handle: u32, volume: f32) void {
        const slot = self.voiceAt(handle) orelse return;
        if (slot.stream) |stream| _ = c.SDL_SetAudioStreamGain(stream, volume);
    }

    /// Re-queues looping voices and retires finished ones. Call once a frame.
    pub fn update(self: *Mixer) void {
        for (self.voices.items) |*slot| {
            if (!slot.active) continue;
            const stream = slot.stream orelse continue;
            if (c.SDL_GetAudioStreamAvailable(stream) > 0) continue;

            if (slot.looping) {
                // Re-queued when the buffer runs dry rather than by queueing
                // the sound twice up front: a loop then costs one sound's
                // worth of memory however long it runs.
                const sound = self.sounds.getPtr(slot.sound) orelse {
                    slot.active = false;
                    continue;
                };
                _ = c.SDL_PutAudioStreamData(stream, sound.samples.ptr, @intCast(sound.samples.len));
                continue;
            }

            slot.active = false;
            slot.sound = .none;
        }
    }

    fn voiceAt(self: *Mixer, handle: u32) ?*Voice {
        if (handle == 0 or handle > self.voices.items.len) return null;
        return &self.voices.items[handle - 1];
    }

    /// A retired voice if there is one, otherwise a new slot. Reusing means a
    /// scene that plays a sound repeatedly does not grow a stream per play.
    fn freeVoice(self: *Mixer) ?usize {
        for (self.voices.items, 0..) |v, i| {
            if (!v.active) return i;
        }
        self.voices.append(self.gpa, .{}) catch return null;
        return self.voices.items.len - 1;
    }
};

/// Starts any player marked `autoplay` that is not already playing, and keeps
/// volumes in step with the components.
///
/// Runs as a system, so a player added by a script or an undo is picked up on
/// the next frame with no special handling.
pub fn step(world: *World, mixer: *Mixer) void {
    const pool = world.pool(AudioStreamPlayer) orelse return;

    for (pool.values()) |*player| {
        if (player.stream == .none) continue;

        if (player.voice != 0) {
            if (mixer.isPlaying(player.voice)) {
                mixer.setVolume(player.voice, player.volume);
                continue;
            }
            // Finished. Cleared so the component does not keep pointing at a
            // voice that has since been handed to another sound.
            player.voice = 0;
            continue;
        }

        if (player.autoplay and !player.started) {
            player.voice = mixer.play(player.stream, player.volume, player.looping);
            player.started = player.voice != 0;
        }
    }

    mixer.update();
}

const testing = std.testing;

/// A one-second 440Hz mono 16-bit WAV, built rather than embedded so the test
/// says what it contains.
fn toneWav(gpa: Allocator, seconds: f32) ![]u8 {
    const rate = 22050;
    const count: u32 = @intFromFloat(@as(f32, rate) * seconds);
    const data_bytes = count * 2;

    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;

    try w.writeAll("RIFF");
    try w.writeInt(u32, 36 + data_bytes, .little);
    try w.writeAll("WAVEfmt ");
    try w.writeInt(u32, 16, .little); // chunk size
    try w.writeInt(u16, 1, .little); // PCM
    try w.writeInt(u16, 1, .little); // mono
    try w.writeInt(u32, rate, .little);
    try w.writeInt(u32, rate * 2, .little); // byte rate
    try w.writeInt(u16, 2, .little); // block align
    try w.writeInt(u16, 16, .little); // bits
    try w.writeAll("data");
    try w.writeInt(u32, data_bytes, .little);

    for (0..count) |i| {
        const t = @as(f32, @floatFromInt(i)) / rate;
        const value = @sin(t * 440 * 2 * std.math.pi) * 12000;
        try w.writeInt(i16, @intFromFloat(value), .little);
    }
    return out.toOwnedSlice();
}

test "a WAV decodes and is converted to the mixer's format" {
    const gpa = testing.allocator;
    var mixer: Mixer = .init(gpa);
    defer mixer.deinit();

    const wav = try toneWav(gpa, 0.5);
    defer gpa.free(wav);

    const id: AssetId = @enumFromInt(1);
    try mixer.load(id, wav);

    const sound = mixer.sounds.getPtr(id).?;
    // Mono 16-bit at 22050 in, stereo f32 at 48000 out: the conversion has to
    // have happened, or binding the stream to the device would fail later.
    try testing.expectEqual(format_channels, sound.spec.channels);
    try testing.expectEqual(@as(c_int, 48000), sound.spec.freq);
    try testing.expect(sound.samples.len > wav.len);
}

const format_channels: c_int = 2;

test "garbage is rejected rather than trusted" {
    const gpa = testing.allocator;
    var mixer: Mixer = .init(gpa);
    defer mixer.deinit();

    try testing.expectError(error.DecodeFailed, mixer.load(@enumFromInt(1), "not a wav"));
    try testing.expectError(error.DecodeFailed, mixer.load(@enumFromInt(2), ""));

    // A valid RIFF header and nothing else: the shape most likely to trip a
    // decoder that trusts its input.
    try testing.expectError(error.DecodeFailed, mixer.load(@enumFromInt(3), "RIFF\x24\x00\x00\x00WAVE"));
}

test "playing queues the sound and draining retires the voice" {
    const gpa = testing.allocator;
    var mixer: Mixer = .init(gpa);
    defer mixer.deinit();
    // Deliberately not opened: with no device the stream still holds data, so
    // playback is observable on a machine with no sound card and in CI.

    const wav = try toneWav(gpa, 0.1);
    defer gpa.free(wav);
    const id: AssetId = @enumFromInt(7);
    try mixer.load(id, wav);

    const handle = mixer.play(id, 1, false);
    try testing.expect(handle != 0);
    try testing.expect(mixer.isPlaying(handle));
    try testing.expect(mixer.queued(handle) > 0);

    // Draining is what the device would do; doing it by hand is what makes
    // "did it finish" checkable without waiting in real time.
    _ = c.SDL_FlushAudioStream(mixer.voices.items[handle - 1].stream);
    var sink: [8192]u8 = undefined;
    while (c.SDL_GetAudioStreamData(mixer.voices.items[handle - 1].stream, &sink, sink.len) > 0) {}

    mixer.update();
    try testing.expect(!mixer.isPlaying(handle));
}

test "a looping voice re-queues itself when it runs dry" {
    const gpa = testing.allocator;
    var mixer: Mixer = .init(gpa);
    defer mixer.deinit();

    const wav = try toneWav(gpa, 0.05);
    defer gpa.free(wav);
    const id: AssetId = @enumFromInt(9);
    try mixer.load(id, wav);

    const handle = mixer.play(id, 1, true);
    const stream = mixer.voices.items[handle - 1].stream;

    _ = c.SDL_FlushAudioStream(stream);
    var sink: [8192]u8 = undefined;
    while (c.SDL_GetAudioStreamData(stream, &sink, sink.len) > 0) {}
    try testing.expectEqual(@as(usize, 0), mixer.queued(handle));

    mixer.update();
    // Still playing, and full again: that is the difference between looping
    // and simply not being retired.
    try testing.expect(mixer.isPlaying(handle));
    try testing.expect(mixer.queued(handle) > 0);
}

test "voices are reused rather than accumulating" {
    const gpa = testing.allocator;
    var mixer: Mixer = .init(gpa);
    defer mixer.deinit();

    const wav = try toneWav(gpa, 0.02);
    defer gpa.free(wav);
    const id: AssetId = @enumFromInt(11);
    try mixer.load(id, wav);

    // A scene that plays a footstep every few frames must not leak a stream
    // per step.
    for (0..20) |_| {
        const handle = mixer.play(id, 1, false);
        try testing.expect(handle != 0);
        mixer.stop(handle);
        mixer.update();
    }
    try testing.expectEqual(@as(usize, 1), mixer.voices.items.len);
}

test "playing an unloaded sound is silent, not fatal" {
    const gpa = testing.allocator;
    var mixer: Mixer = .init(gpa);
    defer mixer.deinit();

    // A scene naming an asset that is missing from the pack should be quiet,
    // not a crash.
    try testing.expectEqual(@as(u32, 0), mixer.play(@enumFromInt(99), 1, false));
    try testing.expect(!mixer.isPlaying(0));
    mixer.stop(0);
    mixer.update();
}

test "the system starts autoplay players once" {
    const gpa = testing.allocator;
    var mixer: Mixer = .init(gpa);
    defer mixer.deinit();

    var world: World = .init(gpa);
    defer world.deinit();

    const wav = try toneWav(gpa, 0.5);
    defer gpa.free(wav);
    const id: AssetId = @enumFromInt(13);
    try mixer.load(id, wav);

    const e = try world.create();
    _ = try world.add(e, AudioStreamPlayer{ .stream = id });

    step(&world, &mixer);
    const handle = world.get(AudioStreamPlayer, e).?.voice;
    try testing.expect(handle != 0);

    // Called every frame, so a second call must not start it again — that
    // would be one voice per frame and a wall of noise.
    step(&world, &mixer);
    try testing.expectEqual(handle, world.get(AudioStreamPlayer, e).?.voice);
    try testing.expectEqual(@as(usize, 1), mixer.voices.items.len);
}

test "a player with autoplay off stays quiet" {
    const gpa = testing.allocator;
    var mixer: Mixer = .init(gpa);
    defer mixer.deinit();

    var world: World = .init(gpa);
    defer world.deinit();

    const wav = try toneWav(gpa, 0.1);
    defer gpa.free(wav);
    const id: AssetId = @enumFromInt(17);
    try mixer.load(id, wav);

    const e = try world.create();
    _ = try world.add(e, AudioStreamPlayer{ .stream = id, .autoplay = false });

    step(&world, &mixer);
    try testing.expectEqual(@as(u32, 0), world.get(AudioStreamPlayer, e).?.voice);
    try testing.expectEqual(@as(usize, 0), mixer.voices.items.len);
}

test "a finished sound does not start itself again" {
    const gpa = testing.allocator;
    var mixer: Mixer = .init(gpa);
    defer mixer.deinit();

    var world: World = .init(gpa);
    defer world.deinit();

    const wav = try toneWav(gpa, 0.02);
    defer gpa.free(wav);
    const id: AssetId = @enumFromInt(23);
    try mixer.load(id, wav);

    const e = try world.create();
    _ = try world.add(e, AudioStreamPlayer{ .stream = id, .looping = false });

    step(&world, &mixer);
    const handle = world.get(AudioStreamPlayer, e).?.voice;
    try testing.expect(handle != 0);

    // Drain it, which is what the device does. `autoplay` means "start when
    // this node appears", not "play forever" — without the distinction a
    // non-looping sound would restart every time it ended and `looping` would
    // mean nothing.
    _ = c.SDL_FlushAudioStream(mixer.voices.items[handle - 1].stream);
    var sink: [8192]u8 = undefined;
    while (c.SDL_GetAudioStreamData(mixer.voices.items[handle - 1].stream, &sink, sink.len) > 0) {}

    // Retiring happens in `update`, at the end of a step, so the frame that
    // drains the voice still sees it as playing and the frame after clears
    // the component. One frame of lag, and nothing downstream can observe it.
    step(&world, &mixer);
    try testing.expect(!mixer.isPlaying(handle));

    step(&world, &mixer);
    try testing.expectEqual(@as(u32, 0), world.get(AudioStreamPlayer, e).?.voice);

    // And it stays silent rather than starting over.
    step(&world, &mixer);
    step(&world, &mixer);
    try testing.expectEqual(@as(u32, 0), world.get(AudioStreamPlayer, e).?.voice);
    try testing.expect(!mixer.isPlaying(handle));
}
