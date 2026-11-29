/*
 * GPU storage for instanced particles (see dagon.graphics.materials.particleInstanced):
 * an instance buffer with one record per particle and small float tables read with texelFetch.
 * Uses only OpenGL 3.3 core features that are also in OpenGL ES 3.0 / WebGL 2.
 */
module dagon.graphics.particleInstances;

import dlib.core.memory;

import derelict.opengl;

import dagon.core.ownership;

// one particle, as read by the vertex shader of ParticleInstancedBackend (64 bytes)
struct ParticleInstance
{
    float[4] positionScale; // initial position, scale
    float[4] velocityExtra; // velocity per second, angle (relativeTwirl) or scale rate (decaying)
    int[4] ints;            // birth frame, lifetime, animation frame, flags (see ParticleInstanceFlags)
    float[4] extra;         // angle increment and acceleration (relativeTwirl), total lifetime (decaying), unused
}
static assert(ParticleInstance.sizeof == 64);

// flags: bits 0-1 kind (0: standard, 1: relative, 2: relativeTwirl, 3: decaying), bit 2 rotate with the base,
// bits 3-8 side filter + 1 (0: every side), bits 9-31 index of the base object in the table of bases
enum ParticleInstanceFlags
{
    kindMask = 3,
    rotate = 4,
    sideShift = 3,
    sideMask = 63,
    baseShift = 9,
}
int particleInstanceFlags(int kind, bool rotate, int sideFilter, int baseIndex)
{
    assert(0 <= kind && kind <= 3);
    assert(sideFilter == int.min || 0 <= sideFilter && sideFilter < ParticleInstanceFlags.sideMask);
    assert(0 <= baseIndex && baseIndex < (1 << (31 - ParticleInstanceFlags.baseShift)));
    int side = sideFilter == int.min ? 0 : sideFilter + 1;
    return kind | (rotate ? ParticleInstanceFlags.rotate : 0) | (side << ParticleInstanceFlags.sideShift) | (baseIndex << ParticleInstanceFlags.baseShift);
}

// The instances of one draw call: a quad (6 vertices from gl_VertexID) per instance.
// Optionally, a transform feedback pass (ParticleBounceProgram) computes the positions of particles that bump off the
// ground into a second buffer, which the draw pass reads as attribute 4.
class ParticleInstanceBuffer: Owner
{
    GLuint vao;
    GLuint vbo;
    size_t capacity = 0; // in instances
    GLuint computeVao = 0; // the instances as points (one vertex per instance), for transform feedback
    GLuint bouncedVbo = 0; // vec4 per instance: computed position (xyz), w = 1 if computed
    size_t bouncedCapacity = 0;

    this(Owner o)
    {
        super(o);
        glGenVertexArrays(1, &vao);
        glGenBuffers(1, &vbo);
        glBindVertexArray(vao);
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        enum stride = cast(GLsizei)ParticleInstance.sizeof;
        glEnableVertexAttribArray(0);
        glVertexAttribPointer(0, 4, GL_FLOAT, GL_FALSE, stride, cast(void*)ParticleInstance.positionScale.offsetof);
        glVertexAttribDivisor(0, 1);
        glEnableVertexAttribArray(1);
        glVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, stride, cast(void*)ParticleInstance.velocityExtra.offsetof);
        glVertexAttribDivisor(1, 1);
        glEnableVertexAttribArray(2);
        glVertexAttribIPointer(2, 4, GL_INT, stride, cast(void*)ParticleInstance.ints.offsetof);
        glVertexAttribDivisor(2, 1);
        glEnableVertexAttribArray(3);
        glVertexAttribPointer(3, 4, GL_FLOAT, GL_FALSE, stride, cast(void*)ParticleInstance.extra.offsetof);
        glVertexAttribDivisor(3, 1);
        glBindVertexArray(0);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
    }

    ~this()
    {
        glDeleteBuffers(1, &vbo);
        glDeleteVertexArrays(1, &vao);
        if (bouncedVbo) glDeleteBuffers(1, &bouncedVbo);
        if (computeVao) glDeleteVertexArrays(1, &computeVao);
    }

    // set up the buffer for computed positions with room for count instances
    void prepareBounced(size_t count)
    {
        if (!computeVao)
        {
            glGenVertexArrays(1, &computeVao);
            glBindVertexArray(computeVao);
            glBindBuffer(GL_ARRAY_BUFFER, vbo);
            enum stride = cast(GLsizei)ParticleInstance.sizeof;
            glEnableVertexAttribArray(0);
            glVertexAttribPointer(0, 4, GL_FLOAT, GL_FALSE, stride, cast(void*)ParticleInstance.positionScale.offsetof);
            glEnableVertexAttribArray(1);
            glVertexAttribPointer(1, 4, GL_FLOAT, GL_FALSE, stride, cast(void*)ParticleInstance.velocityExtra.offsetof);
            glEnableVertexAttribArray(2);
            glVertexAttribIPointer(2, 4, GL_INT, stride, cast(void*)ParticleInstance.ints.offsetof);
            glEnableVertexAttribArray(3);
            glVertexAttribPointer(3, 4, GL_FLOAT, GL_FALSE, stride, cast(void*)ParticleInstance.extra.offsetof);
            glBindVertexArray(0);
            glBindBuffer(GL_ARRAY_BUFFER, 0);
        }
        if (count > bouncedCapacity)
        {
            if (!bouncedVbo) glGenBuffers(1, &bouncedVbo);
            bouncedCapacity = count < 64 ? 64 : count + count / 2;
            glBindBuffer(GL_ARRAY_BUFFER, bouncedVbo);
            glBufferData(GL_ARRAY_BUFFER, bouncedCapacity * 4 * float.sizeof, null, GL_DYNAMIC_COPY);
            glBindBuffer(GL_ARRAY_BUFFER, 0);
            // attribute 4 of the draw pass
            glBindVertexArray(vao);
            glBindBuffer(GL_ARRAY_BUFFER, bouncedVbo);
            glEnableVertexAttribArray(4);
            glVertexAttribPointer(4, 4, GL_FLOAT, GL_FALSE, 0, null);
            glVertexAttribDivisor(4, 1);
            glBindVertexArray(0);
            glBindBuffer(GL_ARRAY_BUFFER, 0);
        }
    }

    // instances[lo..hi] changed; if the buffer has to grow, all instances are uploaded
    void upload(ParticleInstance[] instances, size_t lo, size_t hi)
    {
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        if (instances.length > capacity)
        {
            capacity = instances.length < 64 ? 64 : instances.length + instances.length / 2;
            glBufferData(GL_ARRAY_BUFFER, capacity * ParticleInstance.sizeof, null, GL_DYNAMIC_DRAW);
            lo = 0;
            hi = instances.length;
        }
        if (lo < hi)
            glBufferSubData(GL_ARRAY_BUFFER, lo * ParticleInstance.sizeof, (hi - lo) * ParticleInstance.sizeof, instances.ptr + lo);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
    }

    void draw(int count)
    {
        if (count <= 0) return;
        glBindVertexArray(vao);
        glDrawArraysInstanced(GL_TRIANGLES, 0, 6, count);
        glBindVertexArray(0);
    }
}

// A table of vec4 values, read in shaders with texelFetch(table, ivec2(k % particleTableWidth, k / particleTableWidth), 0).
enum particleTableWidth = 1024;
class ParticleTable: Owner
{
    GLuint texture;
    int length = 0; // in vec4 values
    int height = 0;

    this(Owner o)
    {
        super(o);
        glGenTextures(1, &texture);
        glBindTexture(GL_TEXTURE_2D, texture);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glBindTexture(GL_TEXTURE_2D, 0);
    }

    ~this()
    {
        glDeleteTextures(1, &texture);
    }

    // values: 4 floats per entry; only the entries [lo, hi) changed (whole rows are uploaded)
    void update(float[] values, size_t lo, size_t hi)
    {
        assert(values.length % 4 == 0);
        auto n = cast(int)(values.length / 4);
        auto rows = (n + particleTableWidth - 1) / particleTableWidth;
        if (rows < 1) rows = 1;
        if (rows != height)
        {
            set(values);
            return;
        }
        length = n;
        if (lo >= hi) return;
        auto firstRow = cast(int)(lo / particleTableWidth);
        auto lastRow = cast(int)((hi - 1) / particleTableWidth);
        glBindTexture(GL_TEXTURE_2D, texture);
        glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
        foreach (row; firstRow .. lastRow + 1)
        {
            auto start = row * particleTableWidth;
            auto count = n - start < particleTableWidth ? n - start : particleTableWidth;
            if (count > 0)
                glTexSubImage2D(GL_TEXTURE_2D, 0, 0, row, count, 1, GL_RGBA, GL_FLOAT, values.ptr + 4 * start);
        }
        glBindTexture(GL_TEXTURE_2D, 0);
    }

    // values: 4 floats per entry
    void set(float[] values)
    {
        assert(values.length % 4 == 0);
        auto n = cast(int)(values.length / 4);
        auto rows = (n + particleTableWidth - 1) / particleTableWidth;
        if (rows < 1) rows = 1;
        glBindTexture(GL_TEXTURE_2D, texture);
        glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
        if (rows != height)
        {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA32F, particleTableWidth, rows, 0, GL_RGBA, GL_FLOAT, null);
            height = rows;
        }
        auto full = n / particleTableWidth;
        if (full)
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, particleTableWidth, full, GL_RGBA, GL_FLOAT, values.ptr);
        if (auto rest = n % particleTableWidth)
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, full, rest, 1, GL_RGBA, GL_FLOAT, values.ptr + 4 * full * particleTableWidth);
        glBindTexture(GL_TEXTURE_2D, 0);
        length = n;
    }

    void bind(int unit)
    {
        glActiveTexture(GL_TEXTURE0 + unit);
        glBindTexture(GL_TEXTURE_2D, texture);
    }

    void unbind(int unit)
    {
        glActiveTexture(GL_TEXTURE0 + unit);
        glBindTexture(GL_TEXTURE_2D, 0);
    }
}
