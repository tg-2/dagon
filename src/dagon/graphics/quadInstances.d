/*
 * 2D quads (e.g. minimap icons) drawn with instancing: each instance has the 2D part of its model matrix (computed by
 * the caller exactly as for a single draw), the texcoords of its atlas cell and its color. The draw pass is
 * InstancedMinimapBackend.
 * OpenGL 3.3 core, using only features that are also in OpenGL ES 3.0 / WebGL 2.
 */
module dagon.graphics.quadInstances;

import std.string: indexOf;

import dlib.math.vector;
import dlib.math.matrix;
import dlib.math.quaternion;
import dlib.math.transformation;
import dlib.image.color;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.rc;
import dagon.graphics.material;
import dagon.graphics.materials.generic;
import dagon.graphics.materials.minimap;

// attribute locations of the instance values (0 and 1 are the vertex and texcoord of the quad)
enum QuadInstanceAttrib
{
    Linear = 2,
    Translation = 3,
    Texcoords = 4,
    Color = 5,
}

struct QuadInstance
{
    Vector4f linear;      // 2x2 part of the model matrix, by columns: m00, m10, m01, m11
    Vector4f translation; // x, y (z, w unused)
    Vector4f texcoords;   // left, top, right, bottom (as ShapeSubQuad)
    Vector4f color;

    // as setTransformationScaled(position, rotation, scaling) followed by drawing the quad
    this(Vector3f position, Quaternionf rotation, Vector3f scaling, Vector4f texcoords, Color4f color)
    {
        auto model = translationMatrix(position) * rotation.toMatrix4x4 * scaleMatrix(scaling);
        linear = Vector4f(model.arrayof[0], model.arrayof[1], model.arrayof[4], model.arrayof[5]);
        translation = Vector4f(model.arrayof[12], model.arrayof[13], 0.0f, 0.0f);
        this.texcoords = texcoords;
        this.color = color;
    }
}
static assert(QuadInstance.sizeof == 64);

class QuadInstanceBuffer: Owner
{
    GLuint vao = 0, quadVbo = 0, eao = 0, vbo = 0;
    int capacity = 0;

    this(Owner o)
    {
        super(o);
        // the unit quad of ShapeSubQuad: vertex (x, y) has texcoords (mix(left, right, x), mix(top, bottom, y))
        static immutable float[16] quad = [0, 1, 0, 1,  0, 0, 0, 0,  1, 0, 1, 0,  1, 1, 1, 1];
        static immutable uint[6] indices = [0, 2, 1, 0, 3, 2];
        glGenBuffers(1, &quadVbo);
        glBindBuffer(GL_ARRAY_BUFFER, quadVbo);
        glBufferData(GL_ARRAY_BUFFER, quad.sizeof, quad.ptr, GL_STATIC_DRAW);
        glGenBuffers(1, &eao);
        glGenBuffers(1, &vbo);
        glGenVertexArrays(1, &vao);
        glBindVertexArray(vao);
        glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, eao);
        glBufferData(GL_ELEMENT_ARRAY_BUFFER, indices.sizeof, indices.ptr, GL_STATIC_DRAW);
        glEnableVertexAttribArray(0);
        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 4 * float.sizeof, null);
        glEnableVertexAttribArray(1);
        glVertexAttribPointer(1, 2, GL_FLOAT, GL_FALSE, 4 * float.sizeof, cast(void*)(2 * float.sizeof));
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        static foreach (k, attrib; [QuadInstanceAttrib.Linear, QuadInstanceAttrib.Translation,
                                    QuadInstanceAttrib.Texcoords, QuadInstanceAttrib.Color])
        {
            glEnableVertexAttribArray(attrib);
            glVertexAttribPointer(attrib, 4, GL_FLOAT, GL_FALSE, QuadInstance.sizeof, cast(void*)(16 * k));
            glVertexAttribDivisor(attrib, 1);
        }
        glBindVertexArray(0);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
    }

    ~this()
    {
        glDeleteVertexArrays(1, &vao);
        glDeleteBuffers(1, &quadVbo);
        glDeleteBuffers(1, &eao);
        glDeleteBuffers(1, &vbo);
    }

    // draw the instances (InstancedMinimapBackend is bound and the texture of the atlas is bound to unit 0)
    void draw(QuadInstance[] instances)
    {
        if (!instances.length) return;
        auto count = cast(int)instances.length;
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        if (count > capacity) capacity = count < 64 ? 64 : count + count / 2;
        glBufferData(GL_ARRAY_BUFFER, capacity * QuadInstance.sizeof, null, GL_STREAM_DRAW); // (orphan)
        glBufferSubData(GL_ARRAY_BUFFER, 0, count * QuadInstance.sizeof, instances.ptr);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
        glBindVertexArray(vao);
        glDrawElementsInstanced(GL_TRIANGLES, 6, GL_UNSIGNED_INT, null, count);
        glBindVertexArray(0);
    }
}

private string replaceOnce(string shader, string from, string to)
{
    auto i = shader.indexOf(from);
    assert(i >= 0 && shader[i + from.length .. $].indexOf(from) < 0, "quadInstances: " ~ from);
    return shader[0 .. i] ~ to ~ shader[i + from.length .. $];
}

// MinimapMaterialBackend with the transformation, texcoords and color of each instance
class InstancedMinimapBackend: MinimapMaterialBackend
{
    private string instancedVsText =
    "
        #version 330 core
        precision highp float;

        uniform mat4 viewMatrix;
        uniform mat4 projectionMatrix;

        layout (location = 0) in vec2 va_Vertex;
        layout (location = 1) in vec2 va_Corner;      // (0, 0): left, top; (1, 1): right, bottom
        layout (location = 2) in vec4 ia_Linear;      // m00, m10, m01, m11
        layout (location = 3) in vec4 ia_Translation;
        layout (location = 4) in vec4 ia_Texcoords;   // left, top, right, bottom
        layout (location = 5) in vec4 ia_Color;

        out vec2 screenPos;
        out vec2 texCoord;
        flat out vec4 instanceColor;

        void main()
        {
            vec2 model = ia_Linear.xy * va_Vertex.x + ia_Linear.zw * va_Vertex.y + ia_Translation.xy;
            vec4 screenPos4 = viewMatrix * vec4(model, 0.0, 1.0);
            gl_Position = projectionMatrix * screenPos4;
            screenPos = screenPos4.xy;
            texCoord = mix(ia_Texcoords.xy, ia_Texcoords.zw, va_Corner);
            instanceColor = ia_Color;
        }
    ";

    override string vertexShaderSrc() { return instancedVsText; }
    override string fragmentShaderSrc()
    {
        auto shader = replaceOnce(super.fragmentShaderSrc(), "uniform vec4 color;", "flat in vec4 instanceColor;");
        return replaceOnce(shader, "frag_color = color*texture(diffuseTexture, texCoord);",
            "frag_color = instanceColor*texture(diffuseTexture, texCoord);");
    }

    GLint viewMatrixLoc;

    this(Owner o)
    {
        super(o);
        viewMatrixLoc = glGetUniformLocation(shaderProgram, "viewMatrix");
    }

    override void bind(GenericMaterial mat, RenderingContext* rc)
    {
        super.bind(mat, rc);
        glUniformMatrix4fv(viewMatrixLoc, 1, GL_FALSE, rc.viewMatrix.arrayof.ptr);
    }
}
