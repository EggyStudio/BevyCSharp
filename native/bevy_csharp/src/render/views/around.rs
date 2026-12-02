//! Bevy's light from all around turned off on a view whose pass gives that light itself
//! ([`ViewDraw::gives_around`](super::ViewDraw::gives_around)), its ambient light and its camera's
//! environment map, so nothing Bevy draws there has to be taken back.
//!
//! A pass adding the light that reaches a surface from all around stands in for Bevy's, which
//! lights every surface as though nothing stood between it and the open sky. Taking Bevy's light
//! back after Bevy has drawn it works where the two are alike, and fails where they are not: in a
//! shade the sky reaches only by bounces, Bevy's light is many times the one the pass gives, and
//! the take-back, made at the pass's own precision from an estimate of what Bevy drew, leaves a
//! rounding of Bevy's light behind, larger than the light the pass adds. So the rule is that
//! nothing is drawn that must be taken back.
//!
//! The bridge keeps its own copy of the camera's map and of the ambient light for the pass and the
//! probes ([`ViewEnvironment`](super::ViewEnvironment), `gi_lights.rs`), so turning Bevy's off
//! leaves the pass all it reads. What is turned off is two fields of Bevy's uniforms for the view,
//! the ambient color in its lights and the camera map's intensity in its light probes, written as
//! zero after Bevy has written both for the frame. Bevy writes them again every frame, so a view
//! whose pass stops is lit by Bevy again from its next frame, and nothing is put back. The camera
//! map's share of the blend with the reflection probes stays as Bevy weighs it, so a reflection
//! probe the view stands in keeps the light it gives, and so do the irradiance volumes.
//!
//! The fields are turned off only in a frame the pass's pipeline is ready to draw in, since a frame
//! without the pass would otherwise lose Bevy's light and gain none. The pass reads the same
//! uniforms when it takes back what Bevy still draws, so whatever a frame holds, the two agree.
//!
//! Every material the view draws reads these uniforms, so one the pass does not light, drawn
//! forward or blended, loses Bevy's light from all around with them.

use super::draws::{DrawPipeline, PreparedViewDraws};
use bevy::ecs::system::{Query, Res};
use bevy::pbr::{
    GpuDirectionalLight, LightMeta, LightProbesBuffer, LightProbesUniform, MAX_DIRECTIONAL_LIGHTS,
    ViewLightProbesUniformOffset, ViewLightsUniformOffset,
};
use bevy::render::render_resource::{PipelineCache, ShaderType};
use bevy::render::renderer::RenderQueue;

/// Where the ambient color lies in Bevy's lights uniform, right after its directional lights.
fn ambient_at() -> u64 {
    // A uniform array's stride and a vec4's place are both rounded up to sixteen bytes.
    let stride = GpuDirectionalLight::min_size().get().next_multiple_of(16);
    (MAX_DIRECTIONAL_LIGHTS as u64 * stride).next_multiple_of(16)
}

/// Where the camera map's intensity lies in Bevy's light probes uniform, the last vec4 of it but
/// for the flag after it.
fn intensity_at() -> u64 {
    LightProbesUniform::min_size().get() - 16
}

/// Writes zeros over the ambient color and the camera map's intensity of each view drawing a pass
/// that gives the light from all around, once the pass's pipeline is ready.
pub(super) fn turn_off_around(
    views: Query<(&PreparedViewDraws, &ViewLightsUniformOffset, Option<&ViewLightProbesUniformOffset>)>,
    lights: Option<Res<LightMeta>>,
    probes: Option<Res<LightProbesBuffer>>,
    cache: Res<PipelineCache>,
    queue: Res<RenderQueue>,
) {
    let Some(lights) = lights.as_ref().and_then(|meta| meta.view_gpu_lights.buffer()) else {
        return;
    };
    let probes = probes.as_ref().and_then(|buffer| buffer.buffer());
    for (draws, lights_at, probes_at) in &views {
        let ready = draws.0.iter().any(|draw| {
            draw.gives_around
                && match &draw.pipeline {
                    DrawPipeline::Cached(id) => cache.get_render_pipeline(*id).is_some(),
                    DrawPipeline::Own(_) => true,
                }
        });
        if !ready {
            continue;
        }
        queue.write_buffer(lights, lights_at.offset as u64 + ambient_at(), &[0; 16]);
        if let (Some(probes), Some(at)) = (probes, probes_at) {
            queue.write_buffer(probes, **at as u64 + intensity_at(), &[0; 4]);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // The places the zeros are written, as Bevy's uniforms lay them out and as the bridge's own
    // mirrors in `bcs_pass.slang` and `bcs_pass_probes.slang` read them. A Bevy whose uniforms move
    // fails here before it lights a view with something other than what was turned off.
    #[test]
    fn places_match_bevys_uniforms() {
        assert_eq!(MAX_DIRECTIONAL_LIGHTS, 10);
        assert_eq!(GpuDirectionalLight::min_size().get(), 400);
        assert_eq!(ambient_at(), 4000);
        assert_eq!(LightProbesUniform::min_size().get(), 1840);
        assert_eq!(intensity_at(), 1824);
    }
}
