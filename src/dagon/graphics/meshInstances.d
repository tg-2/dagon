/*
 * Static meshes (e.g. spell effects) drawn with instancing: each instance has its model matrix (computed by the
 * caller exactly as for a single draw) and optionally its own alpha, energy and information. The draw passes are
 * InstancedGeometryBackend and InstancedShadelessBackend (dagon.graphics.materials.meshInstanced).
 * OpenGL 3.3 core, using only features that are also in OpenGL ES 3.0 / WebGL 2.
 */
module dagon.graphics.meshInstances;

import dlib.math.vector;
import dlib.math.matrix;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.mesh;

// attribute locations of the instance values (0..3 are used by Mesh)
enum MeshInstanceAttrib
{
    Row0 = 4,
    Row1 = 5,
    Row2 = 6,
    Effects = 7,
    Information = 8,
}

// morph targets (second mesh) of InstancedMorphBackend / InstancedShadelessMorphBackend (3 to 5 are taken by the
// instance attributes)
enum MorphInstanceAttrib
{
    Vertices2 = 9,
    Normals2 = 10,
    Texcoords2 = 11,
}

enum MeshInstanceFlags
{
    alpha = 1,       // use the alpha of the instance instead of the one of the material
    energy = 2,      // use the energy of the instance instead of the one of the material
    information = 4, // use the information of the instance instead of the one of the material
    color = 8,       // the information of the instance is its color (rgb; the information comes from the material)
    untextured = 16, // ignore the diffuse texture (as with a white texture)
}

struct MeshInstance
{
    Vector4f[3] rows;              // first three rows of the model matrix
    float alpha = 1.0f;
    float energy = 1.0f;
    float flags = 0.0f;            // MeshInstanceFlags
    float morphProgress = 0.0f;    // (morph backends) 0: first mesh, 1: second mesh
    Vector4f information;

    this(Matrix4x4f model)
    {
        foreach (r; 0 .. 3)
            rows[r] = Vector4f(model.arrayof[r], model.arrayof[4 + r], model.arrayof[8 + r], model.arrayof[12 + r]);
    }

    // (InstancedShadelessBackend) the color of the instance instead of the one of the material
    void setColor(Vector4f color)
    {
        information = color;
        flags = cast(float)((cast(int)flags & ~MeshInstanceFlags.information) | MeshInstanceFlags.color);
    }
}
static assert(MeshInstance.sizeof == 80);

class MeshInstanceBuffer: Owner
{
    GLuint vbo;
    int capacity = 0;

    static struct MeshVao { Mesh mesh; GLuint vao; }
    MeshVao[] meshVaos;
    GLuint[Mesh] vaoByMesh;
    static struct MorphVao { Mesh mesh1, mesh2; GLuint vao; }
    MorphVao[] morphVaos;
    static struct MorphKey
    {
        Mesh mesh1, mesh2;
        size_t toHash() const nothrow @trusted { return cast(size_t)cast(void*)mesh1 * 31 + cast(size_t)cast(void*)mesh2; }
        bool opEquals(ref const MorphKey other) const nothrow @trusted { return mesh1 is other.mesh1 && mesh2 is other.mesh2; }
    }
    GLuint[MorphKey] vaoByMeshes;

    this(Owner o)
    {
        super(o);
        glGenBuffers(1, &vbo);
    }

    ~this()
    {
        foreach (ref m; meshVaos) glDeleteVertexArrays(1, &m.vao);
        foreach (ref m; morphVaos) glDeleteVertexArrays(1, &m.vao);
        glDeleteBuffers(1, &vbo);
    }

    // a vertex array with the buffers of the mesh and the instance attributes
    private GLuint vaoFor(Mesh mesh)
    {
        if (auto p = mesh in vaoByMesh) return *p; // (O(1) per draw)
        auto vao = makeVao(mesh);
        glBindVertexArray(0);
        meshVaos ~= MeshVao(mesh, vao);
        vaoByMesh[mesh] = vao;
        return vao;
    }

    // the same with the buffers of the morph target (mesh2, same triangles as mesh1)
    private GLuint vaoFor(Mesh mesh1, Mesh mesh2)
    {
        if (auto p = MorphKey(mesh1, mesh2) in vaoByMeshes) return *p; // (O(1) per draw)
        auto vao = makeVao(mesh1);
        glEnableVertexAttribArray(MorphInstanceAttrib.Vertices2);
        glBindBuffer(GL_ARRAY_BUFFER, mesh2.vbo);
        glVertexAttribPointer(MorphInstanceAttrib.Vertices2, 3, GL_FLOAT, GL_FALSE, 0, null);
        glEnableVertexAttribArray(MorphInstanceAttrib.Normals2);
        glBindBuffer(GL_ARRAY_BUFFER, mesh2.nbo);
        glVertexAttribPointer(MorphInstanceAttrib.Normals2, 3, GL_FLOAT, GL_FALSE, 0, null);
        glEnableVertexAttribArray(MorphInstanceAttrib.Texcoords2);
        glBindBuffer(GL_ARRAY_BUFFER, mesh2.tbo);
        glVertexAttribPointer(MorphInstanceAttrib.Texcoords2, 2, GL_FLOAT, GL_FALSE, 0, null);
        glBindVertexArray(0);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
        morphVaos ~= MorphVao(mesh1, mesh2, vao);
        vaoByMeshes[MorphKey(mesh1, mesh2)] = vao;
        return vao;
    }

    // (leaves the vertex array bound)
    private GLuint makeVao(Mesh mesh)
    {
        GLuint vao;
        glGenVertexArrays(1, &vao);
        glBindVertexArray(vao);
        glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, mesh.eao);
        glEnableVertexAttribArray(VertexAttrib.Vertices);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.vbo);
        glVertexAttribPointer(VertexAttrib.Vertices, 3, GL_FLOAT, GL_FALSE, 0, null);
        glEnableVertexAttribArray(VertexAttrib.Normals);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.nbo);
        glVertexAttribPointer(VertexAttrib.Normals, 3, GL_FLOAT, GL_FALSE, 0, null);
        glEnableVertexAttribArray(VertexAttrib.Texcoords);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.tbo);
        glVertexAttribPointer(VertexAttrib.Texcoords, 2, GL_FLOAT, GL_FALSE, 0, null);
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        static foreach (k, attrib; [MeshInstanceAttrib.Row0, MeshInstanceAttrib.Row1, MeshInstanceAttrib.Row2,
                                    MeshInstanceAttrib.Effects, MeshInstanceAttrib.Information])
        {
            glEnableVertexAttribArray(attrib);
            glVertexAttribPointer(attrib, 4, GL_FLOAT, GL_FALSE, MeshInstance.sizeof, cast(void*)(16 * k));
            glVertexAttribDivisor(attrib, 1);
        }
        glBindBuffer(GL_ARRAY_BUFFER, 0);
        return vao;
    }

    // draw the instances with the mesh (the material is bound with an instanced backend)
    void draw(Mesh mesh, MeshInstance[] instances)
    {
        if (!instances.length || !mesh.canRender) return;
        upload(instances);
        glBindVertexArray(vaoFor(mesh));
        glDrawElementsInstanced(GL_TRIANGLES, cast(GLsizei)mesh.indices.length * 3, GL_UNSIGNED_INT, null, cast(int)instances.length);
        glBindVertexArray(0);
    }

    // draw the instances morphing mesh1 into mesh2 (as mesh1.morph(mesh2), with an instanced morph backend)
    void drawMorph(Mesh mesh1, Mesh mesh2, MeshInstance[] instances)
    {
        if (!instances.length || !mesh1.canRender || !mesh2.canRender) return;
        upload(instances);
        glBindVertexArray(vaoFor(mesh1, mesh2));
        glDrawElementsInstanced(GL_TRIANGLES, cast(GLsizei)mesh1.indices.length * 3, GL_UNSIGNED_INT, null, cast(int)instances.length);
        glBindVertexArray(0);
    }

    private void upload(MeshInstance[] instances)
    {
        auto count = cast(int)instances.length;
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        if (count > capacity)
        {
            capacity = count < 64 ? 64 : count + count / 2;
            glBufferData(GL_ARRAY_BUFFER, capacity * MeshInstance.sizeof, null, GL_STREAM_DRAW);
        }
        else glBufferData(GL_ARRAY_BUFFER, capacity * MeshInstance.sizeof, null, GL_STREAM_DRAW); // (orphan)
        glBufferSubData(GL_ARRAY_BUFFER, 0, count * MeshInstance.sizeof, instances.ptr);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
    }
}
