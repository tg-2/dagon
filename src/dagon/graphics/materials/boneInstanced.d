/*
 * Backends for skinned meshes drawn with instancing (see dagon.graphics.boneInstances): the vertex shaders skin with
 * the bone matrices of the frame of each instance from the pose table, then rotate, scale and translate by the
 * instance. The fragment shaders are the ones of BoneBackend, ShadelessBoneBackend and BoneShadowBackend, with
 * per-instance values instead of uniforms: `information`; in InstancedBoneBackend `petrified` and the slime texture
 * (slimed creatures); in InstancedShadelessBoneBackend `alpha` and `energy` and then also `petrified` and the slime
 * texture (transparent creatures, speed-up shadows).
 * OpenGL 3.3 core, using only features that are also in OpenGL ES 3.0 / WebGL 2.
 */
module dagon.graphics.materials.boneInstanced;

import std.string: indexOf, replace;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.rc;
import dagon.graphics.material;
import dagon.graphics.texture: Texture;
import dagon.graphics.materials.generic;
import dagon.graphics.materials.bone: BoneBackend;
import dagon.graphics.materials.shadelessBone: ShadelessBoneBackend;
import dagon.graphics.shadow: BoneShadowBackend;
import dagon.graphics.particleInstances: particleTableWidth;
import dagon.graphics.boneInstances;

enum poseTableUnit = 8;
enum slimeTextureUnit = 9;

enum boneInstanceGLSL = "
        layout (location = 0) in vec3 va_Vertex0;
        layout (location = 1) in vec3 va_Vertex1;
        layout (location = 2) in vec3 va_Vertex2;
        layout (location = 3) in vec3 va_Normal;
        layout (location = 4) in vec2 va_Texcoord;
        layout (location = 5) in uvec3 va_BoneIndices;
        layout (location = 6) in vec3 va_Weights;

        layout (location = 7) in vec4 ia_PositionScale;  // position, scale
        layout (location = 8) in vec4 ia_Rotation;       // quaternion x, y, z, w
        layout (location = 9) in vec4 ia_Information;
        layout (location = 10) in vec4 ia_Parameters;    // pose index, bulk, petrified, casts shadow
        layout (location = 11) in vec4 ia_Effects;       // alpha, energy, has alpha and energy, slimed

        uniform highp sampler2D poseTable;               // 4 entries (columns) per bone matrix
        uniform mat4 viewMatrix;
        uniform mat4 projectionMatrix;

        vec4 poseEntry(int k)
        {
            return texelFetch(poseTable, ivec2(k % " ~ particleTableWidthString ~ ", k / " ~ particleTableWidthString ~ "), 0);
        }
        mat4 bone(uint index)
        {
            int k = 4 * (int(ia_Parameters.x + 0.5) + int(index));
            return mat4(poseEntry(k), poseEntry(k + 1), poseEntry(k + 2), poseEntry(k + 3));
        }
        vec3 instanceRotate(vec3 v)
        {
            vec3 q = ia_Rotation.xyz;
            return v + 2.0 * cross(q, cross(q, v) + ia_Rotation.w * v);
        }
        // skinned vertex in model space (as BoneBackend)
        vec3 skinnedVertex()
        {
            float bulk = ia_Parameters.y;
            vec4 v = bone(va_BoneIndices.x) * vec4(bulk * va_Vertex0, 1.0) * va_Weights.x
                   + bone(va_BoneIndices.y) * vec4(bulk * va_Vertex1, 1.0) * va_Weights.y
                   + bone(va_BoneIndices.z) * vec4(bulk * va_Vertex2, 1.0) * va_Weights.z;
            return v.xyz;
        }
        vec3 instanceWorld(vec3 v)
        {
            return ia_PositionScale.xyz + instanceRotate(ia_PositionScale.w * v);
        }
";

private enum particleTableWidthString = "1024";
static assert(particleTableWidth == 1024);

// fragment shaders: information (and petrified) from the instance
private string instancedFragment(string shader, bool instancePetrified)
{
    shader = replaceOnce(shader, "uniform vec4 information;",
        "flat in vec4 instanceInformation;\n#define information instanceInformation");
    if (instancePetrified)
        shader = replaceOnce(shader, "uniform bool petrified;",
            "flat in float instancePetrified;\n#define petrified (instancePetrified > 0.5)");
    return shader;
}
private string replaceOnce(string shader, string from, string to)
{
    auto i = shader.indexOf(from);
    assert(i >= 0 && shader[i + from.length .. $].indexOf(from) < 0, "boneInstanced: " ~ from);
    return shader[0 .. i] ~ to ~ shader[i + from.length .. $];
}

mixin template PoseTableBinding()
{
    GLint viewMatrixLoc, poseTableLoc;

    private void initPoseTable()
    {
        viewMatrixLoc = glGetUniformLocation(shaderProgram, "viewMatrix");
        poseTableLoc = glGetUniformLocation(shaderProgram, "poseTable");
    }

    override void bind(GenericMaterial mat, RenderingContext* rc)
    {
        super.bind(mat, rc);
        glUniformMatrix4fv(viewMatrixLoc, 1, GL_FALSE, rc.viewMatrix.arrayof.ptr);
        glUniform1i(poseTableLoc, poseTableUnit);
    }

    // the poses of the model drawn next (after bind)
    void setPoseTable(PoseTable poses)
    {
        poses.table.bind(poseTableUnit);
        glActiveTexture(GL_TEXTURE0);
    }
}

mixin template SlimeTextureBinding()
{
    GLint slimeTextureLoc;

    private void initSlimeTexture()
    {
        slimeTextureLoc = glGetUniformLocation(shaderProgram, "slimeTexture");
    }

    // the texture of slimed creatures (after bind)
    void setSlimeTexture(Texture slime)
    {
        glUniform1i(slimeTextureLoc, slimeTextureUnit);
        glActiveTexture(GL_TEXTURE0 + slimeTextureUnit);
        if (slime) slime.bind();
        else glBindTexture(GL_TEXTURE_2D, 0);
        glActiveTexture(GL_TEXTURE0);
    }
}

class InstancedBoneBackend: BoneBackend
{
    private string instancedVsText =
    "
        #version 330 core
        precision highp float;
" ~ boneInstanceGLSL ~ "
        out vec2 texCoord;
        out vec3 eyePosition;
        out vec3 eyeNormal;

        out vec4 blurPosition;
        out vec4 prevPosition;

        flat out vec4 instanceInformation;
        flat out float instancePetrified;
        flat out float instanceSlimed;

        void main()
        {
            texCoord = va_Texcoord;
            instanceInformation = ia_Information;
            instancePetrified = ia_Parameters.z;
            instanceSlimed = ia_Effects.w;
            vec3 normal = (bone(va_BoneIndices.x) * vec4(va_Normal, 0.0)).xyz;
            eyeNormal = (viewMatrix * vec4(instanceRotate(normal), 0.0)).xyz;
            vec4 pos = viewMatrix * vec4(instanceWorld(skinnedVertex()), 1.0);
            eyePosition = pos.xyz;
            gl_Position = projectionMatrix * pos;
            blurPosition = gl_Position;
            prevPosition = gl_Position; // no velocity for motion blur (as BoneBackend with identity blur matrices)
        }
    ";

    override string vertexShaderSrc() { return instancedVsText; }
    override string fragmentShaderSrc()
    {
        // slimed: the slime texture instead of the diffuse texture (the other textures are unchanged)
        auto shader = instancedFragment(super.fragmentShaderSrc(), true);
        shader = replaceOnce(shader, "uniform sampler2D diffuseTexture;",
            "uniform sampler2D diffuseTexture;\nuniform sampler2D slimeTexture;\nflat in float instanceSlimed;");
        return replaceOnce(shader, "vec4 diffuseColor = texture(diffuseTexture, shiftedTexCoord);",
            "vec4 diffuseColor = texture(diffuseTexture, shiftedTexCoord);\n" ~
            "            vec4 slimeColor = texture(slimeTexture, shiftedTexCoord);\n" ~
            "            if (instanceSlimed > 0.5) diffuseColor = slimeColor;");
    }

    mixin PoseTableBinding;
    mixin SlimeTextureBinding;

    this(Owner o)
    {
        super(o);
        initPoseTable();
        initSlimeTexture();
    }
}

class InstancedShadelessBoneBackend: ShadelessBoneBackend
{
    private string instancedVsText =
    "
        #version 330 core
        precision highp float;
" ~ boneInstanceGLSL ~ "
        out vec2 texCoord;

        flat out vec4 instanceInformation;
        flat out vec3 instanceAlphaEnergy;
        flat out vec2 instancePetrifiedSlimed;

        void main()
        {
            texCoord = va_Texcoord;
            instanceInformation = ia_Information;
            instanceAlphaEnergy = ia_Effects.xyz;
            instancePetrifiedSlimed = vec2(ia_Parameters.z, ia_Effects.w);
            gl_Position = projectionMatrix * viewMatrix * vec4(instanceWorld(skinnedVertex()), 1.0);
        }
    ";

    override string vertexShaderSrc() { return instancedVsText; }
    mixin SlimeTextureBinding;
    override string fragmentShaderSrc()
    {
        // alpha and energy from the instance if it has them (transparent creatures, speed-up shadows), and then also
        // petrified and slimed; otherwise (parts of opaque creatures) all from the material, as before
        auto shader = instancedFragment(super.fragmentShaderSrc(), false);
        shader = replaceOnce(shader, "uniform bool petrified;",
            "uniform bool petrified;\nflat in vec2 instancePetrifiedSlimed;\nuniform sampler2D slimeTexture;\n" ~
            "bool instancePetrified() { return instanceAlphaEnergy.z > 0.5 ? instancePetrifiedSlimed.x > 0.5 : petrified; }\n" ~
            "bool instanceSlimed() { return instanceAlphaEnergy.z > 0.5 && instancePetrifiedSlimed.y > 0.5; }");
        shader = replaceOnce(shader, "vec4 col = texture(diffuseTexture, texCoord);",
            "vec4 col = texture(diffuseTexture, texCoord);\n" ~
            "            vec4 slimeCol = texture(slimeTexture, texCoord);\n" ~
            "            if (instanceSlimed()) col = slimeCol;");
        shader = replaceOnce(shader, "if (petrified) {", "if (instancePetrified()) {");
        shader = replaceOnce(shader, "uniform float energy;",
            "uniform float energy;\nflat in vec3 instanceAlphaEnergy;\n" ~
            "float instanceAlpha() { return instanceAlphaEnergy.z > 0.5 ? instanceAlphaEnergy.x : alpha; }\n" ~
            "float instanceEnergy() { return instanceAlphaEnergy.z > 0.5 ? instanceAlphaEnergy.y : energy; }");
        shader = replaceOnce(shader, "frag_color = vec4(toLinear(col.rgb*color.rgb) * energy, col.a * alpha);",
            "frag_color = vec4(toLinear(col.rgb*color.rgb) * instanceEnergy(), col.a * instanceAlpha());");
        return replaceOnce(shader, "frag_luma = vec4(energy*luminance(col.rgb), 0.0, 0.0, 1.0);",
            "frag_luma = vec4(instanceEnergy()*luminance(col.rgb), 0.0, 0.0, 1.0);");
    }

    mixin PoseTableBinding;

    this(Owner o)
    {
        super(o);
        initPoseTable();
        initSlimeTexture();
    }
}

class InstancedBoneShadowBackend: BoneShadowBackend
{
    private string instancedVsText =
    "
        #version 330 core
        precision highp float;
" ~ boneInstanceGLSL ~ "
        out vec2 texCoord;

        void main()
        {
            texCoord = va_Texcoord;
            if (ia_Parameters.w < 0.5) // does not cast a shadow: degenerate triangle
            {
                gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
                return;
            }
            gl_Position = projectionMatrix * viewMatrix * vec4(instanceWorld(skinnedVertex()), 1.0);
        }
    ";

    override string vertexShaderSrc() { return instancedVsText; }

    mixin PoseTableBinding;

    this(Owner o)
    {
        super(o);
        initPoseTable();
    }
}
