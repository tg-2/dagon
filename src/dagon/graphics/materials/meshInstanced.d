/*
 * Backends for static meshes drawn with instancing (see dagon.graphics.meshInstances): the vertex shaders transform
 * by the model matrix of each instance; the fragment shaders are the ones of GeometryPassBackend and
 * ShadelessBackend, with alpha, energy and information of the instance where it has them.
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

private string replaceOnce(string shader, string from, string to)
{
    auto i = shader.indexOf(from);
    assert(i >= 0 && shader[i + from.length .. $].indexOf(from) < 0, "meshInstanced: " ~ from);
    return shader[0 .. i] ~ to ~ shader[i + from.length .. $];
}

// information of the instance where it has one
private string instanceInformationFragment(string shader)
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

        flat out vec4 instanceInformation;
        flat out float instanceHasInformation;
        flat out vec4 instanceAlphaEnergy; // alpha, energy, has alpha, has energy

        void main()
        {
            texCoord = va_Texcoord;
            instanceInformation = ia_Information;
            instanceHasInformation = instanceFlag(4) ? 1.0 : 0.0;
            instanceAlphaEnergy = vec4(ia_Effects.xy, instanceFlag(1) ? 1.0 : 0.0, instanceFlag(2) ? 1.0 : 0.0);
            gl_Position = projectionMatrix * viewMatrix * instanceModel(vec4(va_Vertex, 1.0));
        }
    ";

    override string vertexShaderSrc() { return instancedVsText; }
    override string fragmentShaderSrc()
    {
        auto shader = instanceInformationFragment(super.fragmentShaderSrc());
        shader = replaceOnce(shader, "uniform float energy;",
            "uniform float energy;\nflat in vec4 instanceAlphaEnergy;\n" ~
            "float instanceAlpha() { return instanceAlphaEnergy.z > 0.5 ? instanceAlphaEnergy.x : alpha; }\n" ~
            "float instanceEnergy() { return instanceAlphaEnergy.w > 0.5 ? instanceAlphaEnergy.y : energy; }");
        shader = replaceOnce(shader, "frag_color = vec4(toLinear(col.rgb*color.rgb) * energy, col.a * alpha);",
            "frag_color = vec4(toLinear(col.rgb*color.rgb) * instanceEnergy(), col.a * instanceAlpha());");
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
