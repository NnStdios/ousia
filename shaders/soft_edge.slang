// Fades what is see-through where it meets something solid, so that no edge
// shows where the two cross: fog, smoke, and dust, but also water at its shore.
// Cheap: one read of the scene's depth.

// How much is left of something at `depth` in front of a solid at `solid`, both m along the view:
// all of it `reach` m or more before that, none at it, falling with the `exponent`th power.
public float softEdge(float solid, float depth, float reach, float exponent)
{
    return reach > 0.0 ? pow(saturate((solid - depth) / reach), exponent) : 1.0;
}
