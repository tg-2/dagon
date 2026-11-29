/*
 * Backend for instanced particles: the vertex shader computes the position, size, transparency and animation
 * frame of each particle at the current frame from its initial state (see dagon.graphics.particleInstances).
 * Same output as ShadelessBackend. OpenGL 3.3 core, using only features that are also in OpenGL ES 3.0 / WebGL 2.
 */
module dagon.graphics.materials.particleInstanced;

import dlib.core.memory;
import dlib.math.vector;
import dlib.math.matrix;
import dlib.image.color;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.rc;
import dagon.graphics.texture;
import dagon.graphics.material;
import dagon.graphics.materials.generic;
import dagon.graphics.particleInstances;

class ParticleInstancedBackend: GLSLMaterialBackend
{
    private string vsText = "
        #version 330 core
        precision highp float;
        precision highp int;
        precision highp sampler2D;

        layout (location = 0) in vec4 ia_PositionScale; // initial position, scale
        layout (location = 1) in vec4 ia_VelocityExtra; // velocity per second, angle (relativeTwirl) or scale rate (decaying)
        layout (location = 2) in ivec4 ia_Ints;         // birth frame, lifetime, animation frame, flags
        layout (location = 3) in vec4 ia_Extra;         // angle increment, acceleration (relativeTwirl), total lifetime (decaying)
        layout (location = 4) in vec4 ia_Bounced;       // position computed by ParticleBounceProgram (w = 1), if useBounced

        uniform mat4 viewMatrix;
        uniform mat4 projectionMatrix;

        uniform int now;            // current frame
        uniform int renderSide;
        uniform float updateFPS;
        uniform float gravity;      // change of velocity.z per frame
        uniform int framesPerMesh;  // frames of each animation frame
        uniform int numMeshes;      // animation frames
        uniform vec4 quad;          // sprite corners 0 (xy) and 2 (zw) at scale 1
        uniform sampler2D curves;   // entry l: x = scale factor, y = alpha at remaining lifetime l
        uniform int numCurves;
        uniform sampler2D atlas;    // entry m: texture coordinates of corners 0 (xy) and 2 (zw) of animation frame m
        uniform sampler2D bases;    // entries 2b and 2b+1: position and rotation of base object b
        uniform bool useBounced;    // standard particles that bump off the ground: position from ia_Bounced

        out vec2 texCoord;
        out float particleAlpha;

        vec4 entry(sampler2D table, int k)
        {
            return texelFetch(table, ivec2(k % " ~ particleTableWidthString ~ ", k / " ~ particleTableWidthString ~ "), 0);
        }

        vec3 rotateQ(vec4 q, vec3 v) // q v q*
        {
            return (q.w * q.w - dot(q.xyz, q.xyz)) * v + 2.0 * dot(q.xyz, v) * q.xyz + 2.0 * q.w * cross(q.xyz, v);
        }

        void main()
        {
            int age = now - ia_Ints.x;
            int flags = ia_Ints.w;
            int sideFilter = ((flags >> 3) & 63) - 1;
            if (age < 0 || age > ia_Ints.y || (sideFilter != -1 && sideFilter != renderSide))
            {
                gl_Position = vec4(0.0, 0.0, 0.0, 1.0); // degenerate triangle
                texCoord = vec2(0.0);
                particleAlpha = 0.0;
                return;
            }
            int kind = flags & 3;
            int lifetime = ia_Ints.y - age; // remaining
            float n = float(age);
            vec3 p = ia_PositionScale.xyz;
            vec3 v = ia_VelocityExtra.xyz / updateFPS; // per frame
            vec4 curve = entry(curves, clamp(lifetime, 0, numCurves - 1));
            vec3 position;
            float size;
            float alpha;
            int mesh;
            if (kind == 3) // decaying: no gravity, scale changes linearly, fades out and animates once
            {
                position = p + n * v;
                size = (ia_PositionScale.w + n * ia_VelocityExtra.w) * curve.x;
                int total = max(1, int(ia_Extra.z));
                int elapsed = max(0, total - lifetime);
                mesh = min(elapsed * numMeshes / total, numMeshes - 1);
                alpha = max(0.0, float(lifetime) / float(total));
            }
            else
            {
                mesh = ((ia_Ints.z + age) % (numMeshes * framesPerMesh)) / framesPerMesh;
                size = ia_PositionScale.w * curve.x;
                alpha = curve.y;
                if (kind == 2) // relativeTwirl: rotating around the base object, z accelerated
                {
                    int b = flags >> 9;
                    vec3 basePosition = entry(bases, 2 * b).xyz;
                    vec3 relative = p + n * v + vec3(0.0, 0.0, ia_Extra.y * n * n / (2.0 * updateFPS * updateFPS));
                    float angle = ia_VelocityExtra.w + n * ia_Extra.x;
                    float c = cos(angle), s = sin(angle);
                    position = basePosition + vec3(c * relative.x + s * relative.y, c * relative.y - s * relative.x, relative.z);
                }
                else
                {
                    vec3 offset = p + n * v - vec3(0.0, 0.0, gravity / updateFPS * (0.5 * n * (n - 1.0)));
                    if (kind == 1) // relative to the base object
                    {
                        int b = flags >> 9;
                        vec3 basePosition = entry(bases, 2 * b).xyz;
                        if ((flags & 4) != 0) position = rotateQ(entry(bases, 2 * b + 1), offset) + basePosition;
                        else position = offset + basePosition;
                    }
                    else if (useBounced && ia_Bounced.w > 0.5) position = ia_Bounced.xyz;
                    else position = offset;
                }
            }
            // corners 0, 1, 2, 2, 3, 0 of the sprite (as in makeSpriteMeshes)
            int k = gl_VertexID % 6;
            int corner = k < 3 ? k : (k == 5 ? 0 : k - 1);
            bool right = corner == 1 || corner == 2;
            bool top = corner == 2 || corner == 3;
            vec4 uv = entry(atlas, mesh);
            texCoord = vec2(right ? uv.z : uv.x, top ? uv.w : uv.y);
            particleAlpha = alpha;
            vec4 eye = viewMatrix * vec4(position, 1.0);
            eye.xy += size * vec2(right ? quad.z : quad.x, top ? quad.w : quad.y); // billboard
            gl_Position = projectionMatrix * eye;
        }
    ";

    private string fsText = "
        #version 330 core
        precision highp float;

        uniform sampler2D diffuseTexture;
        uniform vec3 color;
        uniform float energy;

        uniform vec4 information;

        in vec2 texCoord;
        in float particleAlpha;

        layout(location = 0) out vec4 frag_color;
        layout(location = 1) out vec4 frag_luma;
        layout(location = 2) out vec4 frag_information;

        float luminance(vec3 color)
        {
            return (
                color.x * 0.27 +
                color.y * 0.67 +
                color.z * 0.06
            );
        }

        vec3 toLinear(vec3 v)
        {
            return pow(v, vec3(2.2));
        }

        void main()
        {
            vec4 col = texture(diffuseTexture, texCoord);
            frag_color = vec4(toLinear(col.rgb*color.rgb) * energy, col.a * particleAlpha);
            frag_luma = vec4(energy*luminance(col.rgb), 0.0, 0.0, 1.0);
            frag_information = information;
        }
    ";

    import std.conv: to;
    enum particleTableWidthString = to!string(particleTableWidth);

    override string vertexShaderSrc() {return vsText;}
    override string fragmentShaderSrc() {return fsText;}

    GLint viewMatrixLoc;
    GLint projectionMatrixLoc;
    GLint nowLoc;
    GLint renderSideLoc;
    GLint updateFPSLoc;
    GLint gravityLoc;
    GLint framesPerMeshLoc;
    GLint numMeshesLoc;
    GLint quadLoc;
    GLint curvesLoc;
    GLint numCurvesLoc;
    GLint atlasLoc;
    GLint basesLoc;
    GLint useBouncedLoc;

    GLint diffuseTextureLoc;
    GLint colorLoc;
    GLint energyLoc;
    GLint informationLoc;

    // texture units of the tables
    enum curvesUnit = 1, atlasUnit = 2, basesUnit = 3;

    this(Owner o)
    {
        super(o);

        viewMatrixLoc = glGetUniformLocation(shaderProgram, "viewMatrix");
        projectionMatrixLoc = glGetUniformLocation(shaderProgram, "projectionMatrix");
        nowLoc = glGetUniformLocation(shaderProgram, "now");
        renderSideLoc = glGetUniformLocation(shaderProgram, "renderSide");
        updateFPSLoc = glGetUniformLocation(shaderProgram, "updateFPS");
        gravityLoc = glGetUniformLocation(shaderProgram, "gravity");
        framesPerMeshLoc = glGetUniformLocation(shaderProgram, "framesPerMesh");
        numMeshesLoc = glGetUniformLocation(shaderProgram, "numMeshes");
        quadLoc = glGetUniformLocation(shaderProgram, "quad");
        curvesLoc = glGetUniformLocation(shaderProgram, "curves");
        numCurvesLoc = glGetUniformLocation(shaderProgram, "numCurves");
        atlasLoc = glGetUniformLocation(shaderProgram, "atlas");
        basesLoc = glGetUniformLocation(shaderProgram, "bases");
        useBouncedLoc = glGetUniformLocation(shaderProgram, "useBounced");

        diffuseTextureLoc = glGetUniformLocation(shaderProgram, "diffuseTexture");
        colorLoc = glGetUniformLocation(shaderProgram, "color");
        energyLoc = glGetUniformLocation(shaderProgram, "energy");
        informationLoc = glGetUniformLocation(shaderProgram, "information");
    }

    // the same for all particles of a frame
    final void setFrame(int now, int renderSide, float updateFPS, ParticleTable bases)
    {
        glUniform1i(nowLoc, now);
        glUniform1i(renderSideLoc, renderSide);
        glUniform1f(updateFPSLoc, updateFPS);
        bases.bind(basesUnit);
        glUniform1i(basesLoc, basesUnit);
    }

    // the same for all particles of a particle type
    final void setType(float gravity, int framesPerMesh, int numMeshes, Vector4f quad, ParticleTable curves, ParticleTable atlas, bool useBounced = false)
    {
        glUniform1i(useBouncedLoc, useBounced ? 1 : 0);
        glUniform1f(gravityLoc, gravity);
        glUniform1i(framesPerMeshLoc, framesPerMesh);
        glUniform1i(numMeshesLoc, numMeshes);
        glUniform4fv(quadLoc, 1, quad.arrayof.ptr);
        curves.bind(curvesUnit);
        glUniform1i(curvesLoc, curvesUnit);
        glUniform1i(numCurvesLoc, curves.length);
        atlas.bind(atlasUnit);
        glUniform1i(atlasLoc, atlasUnit);
    }

    final void setInformation(Vector4f information)
    {
        glUniform4fv(informationLoc, 1, information.arrayof.ptr);
    }

    override void bind(GenericMaterial mat, RenderingContext* rc)
    {
        glUseProgram(shaderProgram);

        glUniformMatrix4fv(viewMatrixLoc, 1, GL_FALSE, rc.viewMatrix.arrayof.ptr);
        glUniformMatrix4fv(projectionMatrixLoc, 1, GL_FALSE, rc.projectionMatrix.arrayof.ptr);

        float energy = 8.0f;
        Color4f color = Color4f(1.0f, 1.0f, 1.0f, 1.0f);
        if (mat)
        {
            auto idiffuse = "diffuse" in mat.inputs;
            auto ienergy = "energy" in mat.inputs;
            auto icolor = "color" in mat.inputs;
            energy = ienergy.asFloat;
            if (icolor) color = Color4f(icolor.asVector4f);
            if (idiffuse.texture is null) idiffuse.texture = makeOnePixelTexture(mat, color);
            glActiveTexture(GL_TEXTURE0);
            idiffuse.texture.bind();
        }
        glUniform1i(diffuseTextureLoc, 0);
        glUniform3fv(colorLoc, 1, color.arrayof.ptr);
        glUniform1f(energyLoc, energy);
        glUniform4fv(informationLoc, 1, rc.information.arrayof.ptr);
    }

    override void unbind(GenericMaterial mat, RenderingContext* rc)
    {
        static foreach (unit; [basesUnit, atlasUnit, curvesUnit])
        {
            glActiveTexture(GL_TEXTURE0 + unit);
            glBindTexture(GL_TEXTURE_2D, 0);
        }
        glActiveTexture(GL_TEXTURE0);
        if (mat)
        {
            auto idiffuse = "diffuse" in mat.inputs;
            idiffuse.texture.unbind();
        }
        glUseProgram(0);
    }
}
