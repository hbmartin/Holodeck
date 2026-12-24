# Holodeck

## Interactive Siri Remote testing

Use the Apple TV Simulator remote to exercise button routes.

## Interactive shader authoring

Entry points can't use Metal function constants. The runtime rejects them because Metal aborts the process when a pipeline uses an unspecialized function.

Keep the catalog body's `float3 shade(float2 p, float time, float2 pixel)` so the shared wrapper can provide `fragmentShader` for older players. To opt in, add a `fragmentShaderWithInput` entry point with the usual stage input and `ShaderUniforms` at `[[buffer(0)]]`, plus `constant ShaderInteractionUniforms &input [[buffer(1)]]`. Buffer 0 still provides the resolution in pixels and shader time in seconds.

Buffer 1 uses this 24-byte Metal layout.

```metal
struct ShaderInteractionUniforms {
    float2 position;
    float2 rippleOrigin;
    float rippleStartTime;
    float padding;
};
```

- `position` is the current pointer in normalized screen coordinates. The top left is `(0, 0)` and the bottom right is `(1, 1)`. Clickpad drags move it relative to its current position. To compare against a pixel, use `in.position.xy / u.resolution` or convert the pointer to pixels with `input.position * u.resolution`.
- Scenes with either `fragmentShaderWithInput` or `fragmentShaderWithEnvironment` capture Play/Pause. Other scenes leave it to tvOS. In an interactive scene, Play/Pause records the pointer in `rippleOrigin` and records the shader time in `rippleStartTime`. The latest press replaces both values. Use `u.time - input.rippleStartTime` for the elapsed time and check for a negative start time to detect idle input.
- A newly activated shader, Mac playback, and offscreen previews start with both positions at `(0.5, 0.5)` and `rippleStartTime` set to `-1`. Render a useful idle scene with those values.

## Environment shader authoring

Keep `float3 shade(float2 p, float time, float2 pixel)` so the wrapper still supplies the required `fragmentShader`. Add `fragmentShaderWithEnvironment` with the same stage input, buffer 0 and interaction buffer 1 as `fragmentShaderWithInput`, plus `constant ShaderEnvironmentUniforms &environment [[buffer(2)]]`. The environment entry point wins when both optional functions exist. Include `fragmentShaderWithInput` too if older players should accept input.

```metal
struct ShaderEnvironmentUniforms {
    float daySeconds;
    float yearFraction;
    float sunAltitude;
    float sunAzimuth;
};
```

Buffer 2 is 16 bytes. Local wall-clock seconds jump from nearly 86400 to 0 at midnight and can jump when the clock changes. Use buffer 0 time for continuous animation. Season phase wraps at 1, with 0 at midwinter and 0.5 at midsummer, shifted by half a year south of the equator. Sun altitude is in radians above the horizon, negative at night. Azimuth is in radians clockwise from north.

Offscreen previews use `(57600, 0.25, 0.39, 4.36)` for a spring afternoon at 16:00. Live playback computes solar direction locally. Shaders receive no geographic coordinates.
