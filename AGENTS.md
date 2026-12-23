# Holodeck

## Interactive Siri Remote testing

Use the Apple TV Simulator remote to exercise button routes. During playback, Menu/Back opens the Gallery, and Select opens Shader Request when requests are available. Left and Right play the previous and next scenes in the Gallery's filtered order. Inside the Gallery, Select plays the focused scene, or returns to the scene that is already playing, and Menu/Back leaves the app. During a manual request the Gallery is locked, so Menu/Back also leaves the app, and Left and Right do nothing.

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
- Scenes without `fragmentShaderWithInput` leave Play/Pause to tvOS. In an interactive scene, Play/Pause records the pointer in `rippleOrigin` and records the shader time in `rippleStartTime`. The latest press replaces both values. Use `u.time - input.rippleStartTime` for the elapsed time and check for a negative start time to detect idle input.
- A newly activated shader, Mac playback, and offscreen previews start with both positions at `(0.5, 0.5)` and `rippleStartTime` set to `-1`. Render a useful idle scene with those values.
