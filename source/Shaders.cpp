#include "Shaders.h"

namespace genlock
{

//---------------------------------------------------------------------------
// The vertex shader passes UV through UNSCALED, which is not what the SDK's
// own mixer example does.
//
// `Add` folds MaxUVDest and MaxUVSrc in here and hands the fragment shader
// two ready-made texture coordinates. That is fine for a plugin that only
// ever fetches at the fragment's own position. This one fetches the key at a
// displaced position, and a displacement expressed in one input's texture
// space is the wrong size in the other's -- so every coordinate here stays in
// picture space and MaxUV is applied once, at each fetch, inside the
// fragment shader.
//---------------------------------------------------------------------------
const char* const kVertexShader = R"(#version 410 core

layout( location = 0 ) in vec4 vPosition;
layout( location = 1 ) in vec2 vUV;

out vec2 uv;

void main()
{
	gl_Position = vPosition;
	uv = vUV;
}
)";

//---------------------------------------------------------------------------
// The genlock.
//---------------------------------------------------------------------------
const char* const kGenlockShader = R"(#version 410 core

//inputTextures[0] -- Dest, the layer BELOW: the incoming video.
uniform sampler2D TextureDest;
//inputTextures[1] -- Src, THIS layer: the computer's picture, fill and key.
uniform sampler2D TextureSrc;

//Each input has its own. They are not the same number and there is no
//circumstance in which using one for the other is safe.
uniform vec2 MaxUVDest;
uniform vec2 MaxUVSrc;
uniform vec2 HalfTexelDest;
uniform vec2 HalfTexelSrc;

//Key.
uniform float KeySource;//0 colour 0, 1 luma, 2 alpha
uniform vec3 KeyColour;
uniform float Tolerance;
uniform float Softness;
uniform float Invert;

//Timing. All of these are picture-space fractions, already reduced on the
//CPU in double -- see Timing.h. The shader never sees a clock.
uniform float KeyDelay; //signed, fraction of picture width
uniform float RollPhase;//0..1 picture heights; exactly 0 while locked
uniform float TearThrow;//fraction of picture width; exactly 0 while locked
uniform float TearBand; //fraction of picture height either side of the seam

//Fader.
uniform float FaderMode;//0 video, 1 overlay, 2 dissolve
uniform float Dissolve;

//Look.
uniform float Fringe;
uniform vec3 EdgeTint;
uniform float Opacity;

in vec2 uv;
out vec4 fragColor;

//The video. Clamped half a texel inside the used area: GL_LINEAR at the
//boundary takes half its weight from the texture's undrawn padding, and on
//a host that hands over a padded texture that padding is whatever was in
//that memory before.
vec4 fetchDest( vec2 p )
{
	vec2 q = clamp( p, HalfTexelDest, vec2( 1.0 ) - HalfTexelDest );
	return texture( TextureDest, q * MaxUVDest );
}

vec4 fetchSrc( vec2 p )
{
	vec2 q = clamp( p, HalfTexelSrc, vec2( 1.0 ) - HalfTexelSrc );
	return texture( TextureSrc, q * MaxUVSrc );
}

//Distance from the seam the roll wraps at, measured the short way round.
float seamDistance( float v )
{
	float seam = fract( -RollPhase );
	return abs( fract( v - seam + 0.5 ) - 0.5 );
}

//Where the computer's picture is this frame. The video does not move; the
//overlay is the thing that has lost lock.
//
//While locked this is the identity: RollPhase and TearThrow are exactly
//zero, fract( p.y ) returns p.y for anything inside the picture, and
//p.x + 0.0 * lean is p.x. Nothing downstream has to special-case it.
vec2 overlayCoord( vec2 p )
{
	float lean = TearBand > 0.0 ? max( 0.0, 1.0 - seamDistance( p.y ) / TearBand ) : 0.0;
	return vec2( p.x + TearThrow * lean, fract( p.y + RollPhase ) );
}

//The key: how much of this pixel is the palette's colour 0, i.e. how much
//of it should be VIDEO. 1 is video, 0 is the computer's own picture.
float keyOf( vec4 s )
{
	//Un-premultiply before measuring a colour: a soft alpha edge is not a
	//darker colour, and keying it as one would put the fringe in a different
	//place on an antialiased overlay than on a hard-edged one.
	vec3 straight = s.a > 0.0031 ? s.rgb / s.a : vec3( 0.0 );

	float away;
	if( KeySource < 0.5 )
		away = length( straight - KeyColour ) * 0.5773502691896258;//1/sqrt(3): the cube's diagonal
	else if( KeySource < 1.5 )
		away = dot( straight, vec3( 0.2126, 0.7152, 0.0722 ) );//Rec. 709 luma
	else
		away = s.a;

	//smoothstep is undefined when its two edges are equal, and Softness
	//reaches zero, so the upper edge is held a hair above the lower one. At
	//that setting the key is a step and the edge lands wherever the sampled
	//colour crosses the threshold, which is inside one texel.
	float k = 1.0 - smoothstep( Tolerance, Tolerance + max( Softness, 1.0e-5 ), away );

	return mix( k, 1.0 - k, Invert );
}

//The composite where this layer is not opaque. Only reached when the key's
//or the fill's sample has alpha below 1, so an opaque layer never runs it.
//
//An Amiga picture has no alpha: whatever the computer did not draw is colour
//0. So a transparent pixel is VIDEO, as colour 0 is -- whatever colour the
//un-premultiply in keyOf guesses for it -- and every verdict of the key is
//scaled by how much of the pixel is there at all. Without this a transparent
//pixel keyed as black, which is not colour 0, so the fill won, and the fill
//there is nothing: the layer below vanished wherever this one was clear.
//
//`onKey` is how much of the pixel the delayed key hands to the computer and
//`onFill` how much of THIS pixel is the computer's picture. Where they agree
//this is the plain premultiplied composite, so a soft edge blends over the
//video rather than over black. Where the key asks for less, the video cuts
//in. Where it asks for more, the rest of this pixel lands on the video:
//colour 0 where nothing was drawn (Key Colour under the Colour 0 key, black
//under Luma and Alpha) plus whatever the key cut out of it. That is the same
//fringe a graphic on an opaque Key Colour background gets, so a see-through
//background keys exactly as a Key Colour one does.
vec4 keyedWithAlpha( vec4 keyPix, vec4 fillPix, vec4 videoPix, float k, float aligned )
{
	float onKey  = keyPix.a * ( 1.0 - k );
	float onFill = fillPix.a * ( 1.0 - aligned );

	vec4 picture = fillPix * ( 1.0 - aligned );//premultiplied, alpha onFill
	vec3 colour0 = KeySource < 0.5 ? KeyColour : vec3( 0.0 );
	vec4 rest    = vec4( colour0 * ( 1.0 - fillPix.a ), 1.0 - fillPix.a ) + fillPix * aligned;//alpha 1 - onFill

	float shown = onFill > 0.0 ? min( onKey / onFill, 1.0 ) : 0.0;
	float spill = onKey > onFill ? ( onKey - onFill ) / ( 1.0 - onFill ) : 0.0;

	return picture * shown + rest * spill + videoPix * ( 1.0 - onKey );
}

void main()
{
	vec4 videoPix = fetchDest( uv );

	vec2 here    = overlayCoord( uv );
	vec4 fillPix = fetchSrc( here );

	//THE WHOLE PLUGIN IS THIS LINE.
	//
	//The key is cut from the computer's picture at a DIFFERENT place from
	//the fill it belongs to, because it arrives on the computer's own pixel
	//clock and that clock is not locked to the incoming video. KeyDelay is
	//where the operator put it; the crawl is already added into it on the
	//CPU, so the displacement walks as the two clocks drift apart.
	vec4 keyPix = fetchSrc( overlayCoord( uv - vec2( KeyDelay, 0.0 ) ) );

	float k       = keyOf( keyPix );
	float aligned = keyOf( fillPix );

	//An opaque layer takes exactly the arithmetic it always has, so it
	//renders the same bytes; `gltest --alpha` holds that.
	vec4 keyed;
	float disagree;
	if( keyPix.a >= 1.0 && fillPix.a >= 1.0 )
	{
		keyed    = mix( fillPix, videoPix, k );
		disagree = abs( k - aligned );
	}
	else
	{
		keyed    = keyedWithAlpha( keyPix, fillPix, videoPix, k, aligned );
		disagree = abs( keyPix.a * ( 1.0 - k ) - fillPix.a * ( 1.0 - aligned ) );
	}

	//Where the delayed key and the fill disagree is the fringe. It is
	//already visible without this -- the disagreement IS the artefact, and
	//it shows as a band of the palette's colour 0 laid over the video, or
	//as video cut into the fill, depending on the sign. What this adds is
	//the chroma crosstalk that comes with it on real hardware.
	keyed.rgb = mix( keyed.rgb, EdgeTint * keyed.a, Fringe * disagree );

	//The Fader and the master blend are ONE mix, and that is what makes the
	//layer's fader the Dissolve pot. Overlay with the layer at x and Dissolve
	//at x with the layer up both hand this line a weight of exactly x -- 1*x
	//and x*1 are exact -- and one instruction given the same bits returns the
	//same bits. As two mixes in a row the two would reach the blend through
	//different instructions, which a compiler is free to fuse differently.
	//At Video the weight is 0 at any Opacity, and mix( video, keyed, 0 ) is
	//the video exactly: keyed is always finite, every division above being
	//guarded. `gltest --fader` holds both.
	float amount = FaderMode > 1.5 ? Dissolve : ( FaderMode > 0.5 ? 1.0 : 0.0 );
	fragColor    = mix( videoPix, keyed, amount * Opacity );
}
)";

} // namespace genlock
