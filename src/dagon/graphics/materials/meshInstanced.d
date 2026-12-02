/*
 * Backends for static meshes drawn with instancing (see dagon.graphics.meshInstances): the vertex shaders transform
 * by the model matrix of each instance; the fragment shaders are the ones of GeometryPassBackend, ShadelessBackend
 * and ShadowBackend, with alpha, energy and information of the instance where it has them.
 * OpenGL 3.3 core, using only features that are also in OpenGL ES 3.0 / WebGL 2.
 */
module dagon.graphics.materials.meshInstanced;

import std.string: indexOf;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.rc;
import dagon.graphics.material;
import dagon.graphics.materials.generic;
import dagon.graphics.gbuffer: GeometryPassBackend;
import dagon.graphics.materials.shadeless: ShadelessBackend;
import dagon.graphics.shadow: ShadowBackend;

enum meshInstanceGLSL = "
        layout (location = 4) in vec4 ia_Row0;         // model matrix, first three rows
        layout (location = 5) in vec4 ia_Row1;
        layout (location = 6) in vec4 ia_Row2;
        layout (location = 7) in vec4 ia_Effects;      // alpha, energy, flags (1: alpha, 2: energy, 4: information)
        layout (location = 8) in vec4 ia_Information;

        uniform mat4 viewMatrix;
        uniform mat4 projectionMatrix;

        vec4 instanceModel(vec4 v)
        {
            return vec4(dot(ia_Row0, v), dot(ia_Row1, v), dot(ia_Row2, v), v.w);
        }
        bool instanceFlag(int flag)
        {
            return (int(ia_Effects.z + 0.5) / flag) % 2 == 1;
        }
";

// outputs of the vertex shaders of the shadeless backends for the instance values used by their fragment shader
enum shadelessInstanceOutputsGLSL = "
        flat out vec4 instanceInformation;
        flat out float instanceHasInformation;
        flat out vec4 instanceAlphaEnergy; // alpha, energy, has alpha, has energy
        flat out vec4 instanceColor;       // rgb, has color
        flat out float instanceUntextured;

        void setShadelessInstanceOutputs()
        {
            instanceInformation = ia_Information;
            instanceHasInformation = instanceFlag(4) ? 1.0 : 0.0;
            instanceAlphaEnergy = vec4(ia_Effects.xy, instanceFlag(1) ? 1.0 : 0.0, instanceFlag(2) ? 1.0 : 0.0);
            instanceColor = vec4(ia_Information.rgb, instanceFlag(8) ? 1.0 : 0.0);
            instanceUntextured = instanceFlag(16) ? 1.0 : 0.0;
        }
";

private string replaceOnce(string shader, string from, string to)
{
    auto i = shader.indexOf(from);
    assert(i >= 0 && shader[i + from.length .. $].indexOf(from) < 0, "meshInstanced: " ~ from);
    return shader[0 .. i] ~ to ~ shader[i + from.length .. $];
}

// information of the instance where it has one (instanceInformation, instanceHasInformation from the vertex shader)
string instanceInformationFragment(string shader)
{
    shader = replaceOnce(shader, "uniform vec4 information;",
        "uniform vec4 information;\nflat in vec4 instanceInformation;\nflat in float instanceHasInformation;");
    return replaceOnce(shader, "frag_information = information;",
        "frag_information = instanceHasInformation > 0.5 ? instanceInformation : information;");
}

mixin template ViewMatrixBinding()
{
    GLint viewMatrixLoc;

    override void bind(GenericMaterial mat, RenderingContext* rc)
    {
        super.bind(mat, rc);
        glUniformMatrix4fv(viewMatrixLoc, 1, GL_FALSE, rc.viewMatrix.arrayof.ptr);
    }
}

class InstancedGeometryBackend: GeometryPassBackend
{
    private string instancedVsText =
    "
        #version 330 core
        precision highp float;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 1) in vec3 va_Normal;
        layout (location = 2) in vec2 va_Texcoord;
" ~ meshInstanceGLSL ~ "
        out vec2 texCoord;
        out vec3 eyePosition;
        out vec3 eyeNormal;

        out vec4 blurPosition;
        out vec4 prevPosition;

        flat out vec4 instanceInformation;
        flat out float instanceHasInformation;

        void main()
        {
            texCoord = va_Texcoord;
            instanceInformation = ia_Information;
            instanceHasInformation = instanceFlag(4) ? 1.0 : 0.0;
            eyeNormal = (viewMatrix * instanceModel(vec4(va_Normal, 0.0))).xyz; // (as normalMatrix = modelView)
            vec4 pos = viewMatrix * instanceModel(vec4(va_Vertex, 1.0));
            eyePosition = pos.xyz;
            gl_Position = projectionMatrix * pos;
            blurPosition = gl_Position;
            prevPosition = gl_Position; // no velocity for motion blur (as with identity blur matrices)
        }
    ";

    override string vertexShaderSrc() { return instancedVsText; }
    override string fragmentShaderSrc() { return instanceInformationFragment(super.fragmentShaderSrc()); }

    mixin ViewMatrixBinding;

    this(Owner o)
    {
        super(o);
        viewMatrixLoc = glGetUniformLocation(shaderProgram, "viewMatrix");
    }
}

class InstancedShadelessBackend: ShadelessBackend
{
    private string instancedVsText =
    "
        #version 330 core
        precision highp float;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 2) in vec2 va_Texcoord;
" ~ meshInstanceGLSL ~ "
        out vec2 texCoord;
" ~ shadelessInstanceOutputsGLSL ~ "
        void main()
        {
            texCoord = va_Texcoord;
            setShadelessInstanceOutputs();
            gl_Position = projectionMatrix * viewMatrix * instanceModel(vec4(va_Vertex, 1.0));
        }
    ";

    override string vertexShaderSrc() { return instancedVsText; }
    override string fragmentShaderSrc()
    {
        auto shader = instanceInformationFragment(super.fragmentShaderSrc());
        shader = replaceOnce(shader, "uniform float energy;",
            "uniform float energy;\nflat in vec4 instanceAlphaEnergy;\nflat in vec4 instanceColor;\nflat in float instanceUntextured;\n" ~
            "float instanceAlpha() { return instanceAlphaEnergy.z > 0.5 ? instanceAlphaEnergy.x : alpha; }\n" ~
            "float instanceEnergy() { return instanceAlphaEnergy.w > 0.5 ? instanceAlphaEnergy.y : energy; }\n" ~
            "vec3 instanceColorRGB() { return instanceColor.w > 0.5 ? instanceColor.rgb : color; }");
        shader = replaceOnce(shader, "vec4 col = texture(diffuseTexture, texCoord);",
            "vec4 col = texture(diffuseTexture, texCoord);\n            if (instanceUntextured > 0.5) col = vec4(1.0);");
        shader = replaceOnce(shader, "frag_color = vec4(toLinear(col.rgb*color.rgb) * energy, col.a * alpha);",
            "frag_color = vec4(toLinear(col.rgb*instanceColorRGB()) * instanceEnergy(), col.a * instanceAlpha());");
        return replaceOnce(shader, "frag_luma = vec4(energy*luminance(col.rgb), 0.0, 0.0, 1.0);",
            "frag_luma = vec4(instanceEnergy()*luminance(col.rgb), 0.0, 0.0, 1.0);");
    }

    mixin ViewMatrixBinding;

    this(Owner o)
    {
        super(o);
        viewMatrixLoc = glGetUniformLocation(shaderProgram, "viewMatrix");
    }
}

// the shadow pass: only the depth, with the alpha test of ShadowBackend (diffuse texture of the material)
class InstancedShadowBackend: ShadowBackend
{
    private string instancedVsText =
    "
        #version 330 core
        precision highp float;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 2) in vec2 va_Texcoord;
" ~ meshInstanceGLSL ~ "
        out vec2 texCoord;

        void main()
        {
            texCoord = va_Texcoord;
            gl_Position = projectionMatrix * viewMatrix * instanceModel(vec4(va_Vertex, 1.0));
        }
    ";

    override string vertexShaderSrc() { return instancedVsText; }

    mixin ViewMatrixBinding;

    this(Owner o)
    {
        super(o);
        viewMatrixLoc = glGetUniformLocation(shaderProgram, "viewMatrix");
    }
}

// Morphing (as Mesh.morph with MorphBackend / ShadelessMorphBackend, whose fragment shaders are the ones of
// GeometryPassBackend / ShadelessBackend): the second mesh at MorphInstanceAttrib, the progress per instance.
enum morphInstanceGLSL = "
        layout (location = 9) in vec3 va_Vertex2;
        layout (location = 10) in vec3 va_Normal2;
        layout (location = 11) in vec2 va_Texcoord2;

        float morphProgress() { return ia_Effects.w; }
";

class InstancedMorphBackend: InstancedGeometryBackend
{
    private string morphVsText =
    "
        #version 330 core
        precision highp float;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 1) in vec3 va_Normal;
        layout (location = 2) in vec2 va_Texcoord;
" ~ meshInstanceGLSL ~ morphInstanceGLSL ~ "
        out vec2 texCoord;
        out vec3 eyePosition;
        out vec3 eyeNormal;

        out vec4 blurPosition;
        out vec4 prevPosition;

        flat out vec4 instanceInformation;
        flat out float instanceHasInformation;

        void main()
        {
            float p = morphProgress();
            texCoord = (1.0 - p) * va_Texcoord + p * va_Texcoord2;
            instanceInformation = ia_Information;
            instanceHasInformation = instanceFlag(4) ? 1.0 : 0.0;
            vec3 normal = normalize((1.0 - p) * va_Normal + p * va_Normal2);
            eyeNormal = (viewMatrix * instanceModel(vec4(normal, 0.0))).xyz; // (as normalMatrix = modelView)
            vec4 pos = viewMatrix * instanceModel(vec4((1.0 - p) * va_Vertex + p * va_Vertex2, 1.0));
            eyePosition = pos.xyz;
            gl_Position = projectionMatrix * pos;
            blurPosition = gl_Position;
            prevPosition = gl_Position; // no velocity for motion blur (as with identity blur matrices)
        }
    ";

    override string vertexShaderSrc() { return morphVsText; }

    this(Owner o)
    {
        super(o);
    }
}

class InstancedShadelessMorphBackend: InstancedShadelessBackend
{
    private string morphVsText =
    "
        #version 330 core
        precision highp float;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 2) in vec2 va_Texcoord;
" ~ meshInstanceGLSL ~ morphInstanceGLSL ~ "
        out vec2 texCoord;
" ~ shadelessInstanceOutputsGLSL ~ "
        void main()
        {
            float p = morphProgress();
            texCoord = (1.0 - p) * va_Texcoord + p * va_Texcoord2;
            setShadelessInstanceOutputs();
            gl_Position = projectionMatrix * viewMatrix * instanceModel(vec4((1.0 - p) * va_Vertex + p * va_Vertex2, 1.0));
        }
    ";

    override string vertexShaderSrc() { return morphVsText; }

    this(Owner o)
    {
        super(o);
    }
}

// the shadow pass of morphing meshes (depth only, alpha test of ShadowBackend)
class InstancedMorphShadowBackend: InstancedShadowBackend
{
    private string morphVsText =
    "
        #version 330 core
        precision highp float;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 2) in vec2 va_Texcoord;
" ~ meshInstanceGLSL ~ morphInstanceGLSL ~ "
        out vec2 texCoord;

        void main()
        {
            float p = morphProgress();
            texCoord = (1.0 - p) * va_Texcoord + p * va_Texcoord2;
            gl_Position = projectionMatrix * viewMatrix * instanceModel(vec4((1.0 - p) * va_Vertex + p * va_Vertex2, 1.0));
        }
    ";

    override string vertexShaderSrc() { return morphVsText; }

    this(Owner o)
    {
        super(o);
    }
}

/*
 * Souls (SacSoul): a grid mesh whose vertices are (column/columns, row/rows, 0), waved in the vertex shader as in the
 * original FLAG::Draw (before: a mesh per soul, computed on the CPU each frame) and drawn as a sprite. Instance values
 * (MeshInstance): rows[0] = position, scale; rows[1] = wave phases x and y, texcoords of the top left corner of the
 * atlas cell; rows[2] = width, height, size of the atlas cell; alpha, energy and information as for meshes.
 */
class InstancedSoulBackend: InstancedShadelessBackend
{
    private string soulVsText =
    "
        #version 330 core
        precision highp float;

        layout (location = 0) in vec3 va_Vertex;
" ~ meshInstanceGLSL ~ "
        out vec2 texCoord;
" ~ shadelessInstanceOutputsGLSL ~ "
        void main()
        {
            setShadelessInstanceOutputs();
            float fc = va_Vertex.x, fr = va_Vertex.y; // column/columns, row/rows
            float phaseX = ia_Row1.x, phaseY = ia_Row1.y;
            float width = ia_Row2.x, height = ia_Row2.y;
            float hx = 0.5 * width, hz = 0.5 * height;
            float a = sin(phaseX + 0.785), b = sin(phaseY + 0.785);
            float x0 = -hx - hx * b * 0.4, depth0 = a * -hx * b, z0 = hz - a * hz * 0.4;
            float s = sin(fr * 1.57 + phaseY);
            float t = sin(fc * 1.57 + phaseX);
            float x = hx * s * 0.4 + x0 + fc * width;
            float depth = t * hx * s + depth0;
            float z = t * hz * 0.4 + z0 - fr * height;
            texCoord = ia_Row1.zw + ia_Row2.zw * vec2(fc, fr);
            // sprite: view * translation(position) * invViewRotation * scale
            vec4 pos = viewMatrix * vec4(ia_Row0.xyz, 1.0) + vec4(ia_Row0.w * vec3(x, z, -depth), 0.0);
            gl_Position = projectionMatrix * pos;
        }
    ";

    override string vertexShaderSrc() { return soulVsText; }

    this(Owner o)
    {
        super(o);
    }
}
