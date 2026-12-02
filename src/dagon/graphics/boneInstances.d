/*
 * Skinned meshes (creatures) drawn with instancing. The poses of all animation frames of a model are uploaded once
 * into a pose table (4 entries per bone matrix, the columns); each instance only has the index of its frame in the
 * table, its transformation and a few per-instance values (see BoneInstance). The draw passes are
 * InstancedBoneBackend, InstancedShadelessBoneBackend and InstancedBoneShadowBackend.
 * OpenGL 3.3 core, using only features that are also in OpenGL ES 3.0 / WebGL 2.
 */
module dagon.graphics.boneInstances;

import dlib.math.vector;
import dlib.math.quaternion;
import dlib.math.matrix;
import dlib.core.memory: New;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.boneMesh;
import dagon.graphics.particleInstances: ParticleTable;

// attribute locations of the instance values (0..6 are used by BoneMesh)
enum BoneInstanceAttrib
{
    PositionScale = 7,
    Rotation = 8,
    Information = 9,
    Parameters = 10,
    Effects = 11,
}

struct BoneInstance
{
    Vector3f position;
    float scale = 1.0f;
    Quaternionf rotation;          // x, y, z, w
    Vector4f information;          // the value written to the information buffer (e.g. the id of the creature)
    float poseIndex = 0.0f;        // index of the first bone matrix of the frame in the pose table
    float bulk = 1.0f;             // scaling of the vertices before skinning
    float petrified = 0.0f;        // 1: petrified look
    float castsShadow = 1.0f;      // 0: not drawn in the shadow pass
    float alpha = 1.0f;            // alpha and energy of transparent creatures (InstancedShadelessBoneBackend),
    float energy = 1.0f;           // used when hasAlphaEnergy is 1, otherwise those of the material
    float hasAlphaEnergy = 0.0f;
    float slimed = 0.0f;           // 1: slime texture instead of the diffuse texture (InstancedBoneBackend)
}
static assert(BoneInstance.sizeof == 80);

// all frames of a model: pose p, bone b is the matrix at entries 4*(p*numBones+b) .. +3 (its columns)
class PoseTable: Owner
{
    ParticleTable table;
    int numBones;

    this(Owner o, float[] matrices, int numBones)
    {
        super(o);
        this.numBones = numBones;
        table = New!ParticleTable(this);
        table.set(matrices);
    }
}

class BoneInstanceBuffer: Owner
{
    GLuint vbo;
    int count = 0;
    int capacity = 0;

    static struct MeshVao { BoneMesh mesh; GLuint vao; }
    MeshVao[] meshVaos;
    GLuint[BoneMesh] vaoByMesh;

    this(Owner o)
    {
        super(o);
        glGenBuffers(1, &vbo);
    }

    ~this()
    {
        foreach (ref m; meshVaos) glDeleteVertexArrays(1, &m.vao);
        glDeleteBuffers(1, &vbo);
    }

    void set(BoneInstance[] instances)
    {
        count = cast(int)instances.length;
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        if (count > capacity)
        {
            capacity = count < 16 ? 16 : count + count / 2;
            glBufferData(GL_ARRAY_BUFFER, capacity * BoneInstance.sizeof, null, GL_STREAM_DRAW);
        }
        if (count)
            glBufferSubData(GL_ARRAY_BUFFER, 0, count * BoneInstance.sizeof, instances.ptr);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
    }

    // a vertex array with the buffers of the mesh and the instance attributes
    private GLuint vaoFor(BoneMesh mesh)
    {
        if (auto p = mesh in vaoByMesh) return *p; // (O(1) per draw)
        GLuint vao;
        glGenVertexArrays(1, &vao);
        glBindVertexArray(vao);
        glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, mesh.eao);
        foreach (i; 0 .. 3)
        {
            glEnableVertexAttribArray(VertexAttrib.Vertices0 + i);
            glBindBuffer(GL_ARRAY_BUFFER, mesh.vbo[i]);
            glVertexAttribPointer(VertexAttrib.Vertices0 + i, 3, GL_FLOAT, GL_FALSE, 0, null);
        }
        glEnableVertexAttribArray(VertexAttrib.Normals);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.nbo);
        glVertexAttribPointer(VertexAttrib.Normals, 3, GL_FLOAT, GL_FALSE, 0, null);
        glEnableVertexAttribArray(VertexAttrib.Texcoords);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.tbo);
        glVertexAttribPointer(VertexAttrib.Texcoords, 2, GL_FLOAT, GL_FALSE, 0, null);
        glEnableVertexAttribArray(VertexAttrib.BoneIndices);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.bio);
        glVertexAttribIPointer(VertexAttrib.BoneIndices, 3, GL_UNSIGNED_INT, 0, null);
        glEnableVertexAttribArray(VertexAttrib.Weights);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.weo);
        glVertexAttribPointer(VertexAttrib.Weights, 3, GL_FLOAT, GL_FALSE, 0, null);

        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        static foreach (k, attrib; [BoneInstanceAttrib.PositionScale, BoneInstanceAttrib.Rotation,
                                    BoneInstanceAttrib.Information, BoneInstanceAttrib.Parameters,
                                    BoneInstanceAttrib.Effects])
        {
            glEnableVertexAttribArray(attrib);
            glVertexAttribPointer(attrib, 4, GL_FLOAT, GL_FALSE, BoneInstance.sizeof, cast(void*)(16 * k));
            glVertexAttribDivisor(attrib, 1);
        }
        glBindVertexArray(0);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
        meshVaos ~= MeshVao(mesh, vao);
        vaoByMesh[mesh] = vao;
        return vao;
    }

    // draw all instances with the mesh (the material is bound, its backend reads the pose table),
    // without the triangles skipStart .. skipStart+skipCount
    void draw(BoneMesh mesh, size_t skipStart = 0, size_t skipCount = 0)
    {
        if (!count || !mesh.canRender) return;
        glBindVertexArray(vaoFor(mesh));
        auto n = mesh.indices.length;
        if (skipCount == 0)
            glDrawElementsInstanced(GL_TRIANGLES, cast(GLsizei)n * 3, GL_UNSIGNED_INT, null, count);
        else
        {
            if (skipStart)
                glDrawElementsInstanced(GL_TRIANGLES, cast(GLsizei)skipStart * 3, GL_UNSIGNED_INT, null, count);
            auto after = skipStart + skipCount;
            if (after < n)
                glDrawElementsInstanced(GL_TRIANGLES, cast(GLsizei)(n - after) * 3, GL_UNSIGNED_INT,
                    cast(void*)(after * 3 * uint.sizeof), count);
        }
        glBindVertexArray(0);
    }
}
