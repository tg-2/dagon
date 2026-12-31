/*
 * Widgets (decorations on the ground) drawn with instancing: an instance buffer per widget type, and a transform
 * feedback pass (WidgetPlacementProgram) that computes the position of each widget on the current terrain once per
 * frame, which the draw passes (WidgetBackend, WidgetShadowBackend) read.
 * The height is computed as in sacengine's SacMap.getGroundHeight: the triangle of the cell (holes from the edges),
 * plane through the map heights plus the terrain displacement texture at its corners. Widgets over holes are on a
 * falling land chunk (they fall with it) or hidden. They can fade out with the distance (fadeRange).
 * Static objects (buildings) use the same placement with StaticInstanceBuffer: each instance keeps its height above the
 * ground, so the instances only change when objects appear, disappear or change visibility, not when the terrain moves.
 * OpenGL 3.3 core, using only features that are also in OpenGL ES 3.0 / WebGL 2.
 */
module dagon.graphics.widgets;

import std.stdio;
import std.conv: to;

import derelict.opengl;

import dlib.math.vector;
import dlib.math.quaternion;

import dagon.core.ownership;
import dagon.graphics.mesh;
import dagon.graphics.particleInstances: ParticleTable, particleTableWidth;

// The widgets of one type: instances (x, y, rotation around the z axis, 0) and their computed positions
// (x, y, z, w = visibility: 0 if not drawn, less than 1 if fading out), attributes 4 (position) and 5 (instance) of the
// draw passes.
class WidgetInstanceBuffer: Owner
{
    GLuint instanceVbo;
    GLuint placementVbo;
    GLuint computeVao;
    int count;

    static struct MeshVao { Mesh mesh; GLuint vao; }
    MeshVao[] meshVaos;
    GLuint[Mesh] vaoByMesh;

    this(Owner o, float[] instances)
    {
        super(o);
        assert(instances.length % 4 == 0);
        count = cast(int)(instances.length / 4);
        glGenBuffers(1, &instanceVbo);
        glBindBuffer(GL_ARRAY_BUFFER, instanceVbo);
        glBufferData(GL_ARRAY_BUFFER, (count ? count : 1) * 4 * float.sizeof, count ? instances.ptr : null, GL_STATIC_DRAW);
        glGenBuffers(1, &placementVbo);
        glBindBuffer(GL_ARRAY_BUFFER, placementVbo);
        glBufferData(GL_ARRAY_BUFFER, (count ? count : 1) * 4 * float.sizeof, null, GL_DYNAMIC_COPY);
        glGenVertexArrays(1, &computeVao);
        glBindVertexArray(computeVao);
        glBindBuffer(GL_ARRAY_BUFFER, instanceVbo);
        glEnableVertexAttribArray(0);
        glVertexAttribPointer(0, 4, GL_FLOAT, GL_FALSE, 0, null);
        glBindVertexArray(0);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
    }

    ~this()
    {
        foreach (ref m; meshVaos) glDeleteVertexArrays(1, &m.vao);
        glDeleteVertexArrays(1, &computeVao);
        glDeleteBuffers(1, &placementVbo);
        glDeleteBuffers(1, &instanceVbo);
    }

    // a vertex array with the buffers of the mesh and the instance attributes
    private GLuint vaoFor(Mesh mesh)
    {
        if (auto p = mesh in vaoByMesh) return *p; // (O(1) per draw)
        GLuint vao;
        glGenVertexArrays(1, &vao);
        glBindVertexArray(vao);
        glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, mesh.eao);
        glEnableVertexAttribArray(0);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.vbo);
        glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, null);
        glEnableVertexAttribArray(1);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.nbo);
        glVertexAttribPointer(1, 3, GL_FLOAT, GL_FALSE, 0, null);
        glEnableVertexAttribArray(2);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.tbo);
        glVertexAttribPointer(2, 2, GL_FLOAT, GL_FALSE, 0, null);
        glEnableVertexAttribArray(4);
        glBindBuffer(GL_ARRAY_BUFFER, placementVbo);
        glVertexAttribPointer(4, 4, GL_FLOAT, GL_FALSE, 0, null);
        glVertexAttribDivisor(4, 1);
        glEnableVertexAttribArray(5);
        glBindBuffer(GL_ARRAY_BUFFER, instanceVbo);
        glVertexAttribPointer(5, 4, GL_FLOAT, GL_FALSE, 0, null);
        glVertexAttribDivisor(5, 1);
        glBindVertexArray(0);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
        meshVaos ~= MeshVao(mesh, vao);
        vaoByMesh[mesh] = vao;
        return vao;
    }

    // draw all widgets with the mesh (the material is bound)
    void draw(Mesh mesh)
    {
        if (!count || !mesh.canRender) return;
        glBindVertexArray(vaoFor(mesh));
        glDrawElementsInstanced(GL_TRIANGLES, cast(GLsizei)mesh.indices.length * 3, GL_UNSIGNED_INT, null, count);
        glBindVertexArray(0);
    }
}

// A static object: position (x, y, height above the ground, or z when absolute = 1: not placed on the terrain),
// rotation, scale (x) and information; attributes 5 to 8 of the draw passes, 4 is the computed position.
struct StaticInstance
{
    Vector4f position;
    Quaternionf rotation;
    Vector4f scale;
    Vector4f information;
}
static assert(StaticInstance.sizeof == 64);

class StaticInstanceBuffer: Owner
{
    GLuint instanceVbo;
    GLuint placementVbo;
    GLuint computeVao;
    int count = 0;
    int capacity = 0;

    static struct MeshVao { Mesh mesh; GLuint vao; }
    MeshVao[] meshVaos;
    GLuint[Mesh] vaoByMesh;

    this(Owner o)
    {
        super(o);
        glGenBuffers(1, &instanceVbo);
        glGenBuffers(1, &placementVbo);
        glGenVertexArrays(1, &computeVao);
        glBindVertexArray(computeVao);
        glBindBuffer(GL_ARRAY_BUFFER, instanceVbo);
        glEnableVertexAttribArray(0);
        glVertexAttribPointer(0, 4, GL_FLOAT, GL_FALSE, StaticInstance.sizeof, null); // (the placement reads x, y)
        glBindVertexArray(0);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
    }

    ~this()
    {
        foreach (ref m; meshVaos) glDeleteVertexArrays(1, &m.vao);
        glDeleteVertexArrays(1, &computeVao);
        glDeleteBuffers(1, &placementVbo);
        glDeleteBuffers(1, &instanceVbo);
    }

    // replace the instances (only needed when they change)
    void set(StaticInstance[] instances)
    {
        count = cast(int)instances.length;
        if (count > capacity)
        {
            capacity = count < 16 ? 16 : count + count / 2;
            glBindBuffer(GL_ARRAY_BUFFER, instanceVbo);
            glBufferData(GL_ARRAY_BUFFER, capacity * StaticInstance.sizeof, null, GL_STATIC_DRAW);
            glBindBuffer(GL_ARRAY_BUFFER, placementVbo);
            glBufferData(GL_ARRAY_BUFFER, capacity * 4 * float.sizeof, null, GL_DYNAMIC_COPY);
        }
        if (count)
        {
            glBindBuffer(GL_ARRAY_BUFFER, instanceVbo);
            glBufferSubData(GL_ARRAY_BUFFER, 0, count * StaticInstance.sizeof, instances.ptr);
        }
        glBindBuffer(GL_ARRAY_BUFFER, 0);
    }

    // a vertex array with the buffers of the mesh and the instance attributes
    private GLuint vaoFor(Mesh mesh)
    {
        if (auto p = mesh in vaoByMesh) return *p; // (O(1) per draw)
        GLuint vao;
        glGenVertexArrays(1, &vao);
        glBindVertexArray(vao);
        glBindBuffer(GL_ELEMENT_ARRAY_BUFFER, mesh.eao);
        glEnableVertexAttribArray(0);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.vbo);
        glVertexAttribPointer(0, 3, GL_FLOAT, GL_FALSE, 0, null);
        glEnableVertexAttribArray(1);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.nbo);
        glVertexAttribPointer(1, 3, GL_FLOAT, GL_FALSE, 0, null);
        glEnableVertexAttribArray(2);
        glBindBuffer(GL_ARRAY_BUFFER, mesh.tbo);
        glVertexAttribPointer(2, 2, GL_FLOAT, GL_FALSE, 0, null);
        glEnableVertexAttribArray(4);
        glBindBuffer(GL_ARRAY_BUFFER, placementVbo);
        glVertexAttribPointer(4, 4, GL_FLOAT, GL_FALSE, 0, null);
        glVertexAttribDivisor(4, 1);
        glBindBuffer(GL_ARRAY_BUFFER, instanceVbo);
        foreach (k; 0 .. 4)
        {
            glEnableVertexAttribArray(5 + k);
            glVertexAttribPointer(5 + k, 4, GL_FLOAT, GL_FALSE, StaticInstance.sizeof, cast(void*)(16 * k));
            glVertexAttribDivisor(5 + k, 1);
        }
        glBindVertexArray(0);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
        meshVaos ~= MeshVao(mesh, vao);
        vaoByMesh[mesh] = vao;
        return vao;
    }

    // draw all instances with the mesh (the material is bound)
    void draw(Mesh mesh)
    {
        if (!count || !mesh.canRender) return;
        glBindVertexArray(vaoFor(mesh));
        glDrawElementsInstanced(GL_TRIANGLES, cast(GLsizei)mesh.indices.length * 3, GL_UNSIGNED_INT, null, count);
        glBindVertexArray(0);
    }
}

// The terrain in shaders (GLSL, inserted after the version and precision lines): the map table (height and edge of
// each vertex), its size, the terrain displacement texture, and the functions that compute heights as SacMap does.
// Used by the widget placement and by effects that lie on the terrain (FrozenGroundBackend).
enum string terrainHeightGlsl = "
        uniform sampler2D map;          // entry j*mapColumns+i: height (x) and edge (y) of vertex (i,j), as now
        uniform int mapColumns;
        uniform int mapRows;
        uniform int mapN;               // cells (i,j) exist for 0<=i, i+1<mapN, 0<=j, j+1<mapM (SacMap.getTrianglesWith)
        uniform int mapM;
        uniform sampler2D displacement; // texel (i,j): displacement of vertex (i,j) (the terrain displacement texture)

        vec4 entry(sampler2D table, int k)
        {
            return texelFetch(table, ivec2(k % " ~ to!string(particleTableWidth) ~ ", k / " ~ to!string(particleTableWidth) ~ "), 0);
        }
        vec4 mapVertex(int j, int i)
        {
            return entry(map, clamp(j, 0, mapRows - 1) * mapColumns + clamp(i, 0, mapColumns - 1));
        }
        bool edge(int j, int i) { return mapVertex(j, i).y != 0.0; }
        float height(int j, int i)
        {
            ivec2 size = textureSize(displacement, 0);
            return mapVertex(j, i).x + texelFetch(displacement, ivec2(clamp(i, 0, size.x - 1), clamp(j, 0, size.y - 1)), 0).r;
        }
        // a triangle is a cell without one corner: 0=(i,j), 1=(i+1,j), 2=(i+1,j+1), 3=(i,j+1) (SacMap.cellInside)
        bool cellInside(int missing, float fx, float fy)
        {
            if (missing == 3) return fy >= 0.0 && fx <= 1.0 && fy <= fx;
            if (missing == 1) return fy <= 1.0 && fx >= 0.0 && fy >= fx;
            if (missing == 0) return fx <= 1.0 && fy <= 1.0 && fx + fy >= 1.0;
            if (missing == 2) return fy >= 0.0 && fx >= 0.0 && fx + fy <= 1.0;
            return false;
        }
        // z = h + gx*fx + gy*fy over the cell (SacMap.getCellPlane)
        vec3 cellPlane(int ci, int cj, int missing)
        {
            float h0 = height(cj, ci), h1 = height(cj, ci + 1), h2 = height(cj + 1, ci + 1), h3 = height(cj + 1, ci);
            if (missing == 3) return vec3(h0, h1 - h0, h2 - h1);
            if (missing == 1) return vec3(h0, h2 - h3, h3 - h0);
            if (missing == 0) return vec3(h2 - (h2 - h3) - (h2 - h1), h2 - h3, h2 - h1);
            return vec3(h0, h1 - h0, h3 - h0);
        }

        // ObjectState.getHeight (SacMap.getHeight): the ground (getTriangle), on a hole the triangle of the inverted
        // triangulation (getTriangle!true), outside of the map 0
        float terrainHeight(vec2 xy)
        {
            int ti = int(xy.x / 10.0), tj = int(xy.y / 10.0);
            if (ti < 0 || ti + 1 >= mapN || tj < 0 || tj + 1 >= mapM) return 0.0;
            bool e0 = edge(tj, ti), e1 = edge(tj, ti + 1), e2 = edge(tj + 1, ti + 1), e3 = edge(tj + 1, ti);
            float fx = (xy.x - 10.0 * float(ti)) * 0.1, fy = (xy.y - 10.0 * float(tj)) * 0.1;
            // getTrianglesWith!false
            int first = -1, other = -1;
            if (!e0) { if (!e2 && !e1) first = 3; }
            else if (!e1 && !e2 && !e3) first = 0;
            if (!e2) { if (!e0 && !e3) other = 1; }
            else if (!e0 && !e1 && !e3) other = 2;
            int a = first != -1 ? first : other, b = first != -1 ? other : -1;
            int missing = -1;
            if (a != -1)
            {
                if (cellInside(a, fx, fy)) missing = a;
                else missing = b;
            }
            if (missing == -1)
            {
                // getTrianglesWith!true
                first = -1; other = -1;
                if (e0) { if (!e2 && !e1) first = 1; }
                else if (!e1 && !e2 && !e3) first = 2;
                if (!e2) { if (!e0 && !e3) other = 3; }
                else if (!e0 && !e1 && !e3) other = 0;
                a = first != -1 ? first : other; b = first != -1 ? other : -1;
                if (a == -1) { a = 3; b = 1; }
                missing = (b == -1 || !cellInside(b, fx, fy)) ? a : b;
            }
            vec3 plane = cellPlane(ti, tj, missing);
            return plane.x + plane.y * fx + plane.z * fy;
        }
";

class WidgetPlacementProgram: Owner
{
    private string vsText = "
        #version 330 core
        precision highp float;
        precision highp int;
        precision highp sampler2D;

        layout (location = 0) in vec4 ia_Widget; // x, y, ... (widgets: rotation, 0; static objects: height, absolute)

" ~ terrainHeightGlsl ~ "
        uniform sampler2D chunks;       // 5 entries per falling land chunk: vertex i, j, presentMask; position;
                                        // baked heights 0..3, 4..7, 8
        uniform int numChunks;
        uniform vec2 fadeCenter;        // the camera
        uniform float fadeRange;        // horizontal distance from which on nothing is drawn, 0: no limit

        out vec4 placement;             // position, w = visibility (0: not drawn)

        // as in the original (WIDGET::DrawWidgetList): full up to 80% of the range, then linear in the squared distance
        float visibility(vec2 xy)
        {
            if (fadeRange <= 0.0) return 1.0;
            vec2 d = (xy - fadeCenter) / fadeRange;
            return clamp((1.0 - dot(d, d)) / (1.0 - 0.8 * 0.8), 0.0, 1.0);
        }

        // falling land chunks (SacMap.fallingLandChunkTriangle): neighbors k of the removed vertex
        const ivec2 neighborOffsets[9] = ivec2[9](ivec2(-1,-1), ivec2(0,-1), ivec2(1,-1), ivec2(1,0), ivec2(1,1), ivec2(0,1), ivec2(-1,1), ivec2(-1,0), ivec2(0,0));
        const ivec3 quadrantVertices[4] = ivec3[4](ivec3(1,7,0), ivec3(1,3,2), ivec3(7,5,6), ivec3(3,5,4));
        const ivec3 fullTriangles[4] = ivec3[4](ivec3(1,8,7), ivec3(1,3,8), ivec3(8,5,7), ivec3(8,3,5));
        const ivec3 o1HoleTriangles[4] = ivec3[4](ivec3(0,8,7), ivec3(2,3,8), ivec3(8,5,6), ivec3(8,4,5));
        const ivec3 o2HoleTriangles[4] = ivec3[4](ivec3(0,1,8), ivec3(1,2,8), ivec3(8,6,7), ivec3(8,3,4));

        float chunkHeight(vec4 h0, vec4 h1, vec4 h2, int k)
        {
            if (k < 4) return h0[k];
            if (k < 8) return h1[k - 4];
            return h2.x;
        }

        void main()
        {
            vec2 xy = ia_Widget.xy;
            int ti = int(xy.x / 10.0), tj = int(xy.y / 10.0);
            if (ti >= 0 && ti + 1 < mapN && tj >= 0 && tj + 1 < mapM)
            {
                // the triangles of the cell in the order of SacMap.getTrianglesWith, the triangle as getTriangleWith
                bool e0 = edge(tj, ti), e1 = edge(tj, ti + 1), e2 = edge(tj + 1, ti + 1), e3 = edge(tj + 1, ti);
                int first = -1, second = -1;
                if (!e0) { if (!e2 && !e1) first = 3; }
                else if (!e1 && !e2 && !e3) first = 0;
                int other = -1;
                if (!e2) { if (!e0 && !e3) other = 1; }
                else if (!e0 && !e1 && !e3) other = 2;
                if (first == -1) first = other;
                else second = other;
                float fx = (xy.x - 10.0 * float(ti)) * 0.1, fy = (xy.y - 10.0 * float(tj)) * 0.1;
                int missing = -1;
                if (first != -1)
                {
                    if (cellInside(first, fx, fy)) missing = first;
                    else missing = second;
                }
                if (missing != -1)
                {
                    vec3 plane = cellPlane(ti, tj, missing);
                    placement = vec4(xy, plane.x + plane.y * fx + plane.z * fy, visibility(xy));
                    return;
                }
            }
            // on a hole: maybe on a falling land chunk
            for (int c = 0; c < numChunks; c++)
            {
                vec4 header = entry(chunks, 5 * c);
                ivec2 vertex = ivec2(int(header.x), int(header.y));
                int presentMask = int(header.z);
                vec2 local = xy - 10.0 * vec2(vertex);
                if (abs(local.x) > 10.0 || abs(local.y) > 10.0) continue;
                vec3 position = entry(chunks, 5 * c + 1).xyz;
                vec4 h0 = entry(chunks, 5 * c + 2), h1 = entry(chunks, 5 * c + 3), h2 = entry(chunks, 5 * c + 4);
                for (int q = 0; q < 4; q++)
                {
                    ivec3 qv = quadrantVertices[q];
                    bool p1 = ((presentMask >> qv.x) & 1) != 0, p2 = ((presentMask >> qv.y) & 1) != 0, pd = ((presentMask >> qv.z) & 1) != 0;
                    ivec3 t;
                    if (p1 && p2) t = fullTriangles[q];
                    else if (p1 && pd) t = o2HoleTriangles[q];
                    else if (p2 && pd) t = o1HoleTriangles[q];
                    else continue;
                    vec2 a = 10.0 * vec2(neighborOffsets[t.x]), b = 10.0 * vec2(neighborOffsets[t.y]), d = 10.0 * vec2(neighborOffsets[t.z]);
                    float det = (b.x - a.x) * (d.y - a.y) - (b.y - a.y) * (d.x - a.x);
                    float u = ((b.x - local.x) * (d.y - local.y) - (b.y - local.y) * (d.x - local.x)) / det;
                    float v = ((d.x - local.x) * (a.y - local.y) - (d.y - local.y) * (a.x - local.x)) / det;
                    float w = 1.0 - u - v;
                    if (u < -1e-5 || v < -1e-5 || w < -1e-5) continue;
                    float center = h2.x;
                    float z = u * (chunkHeight(h0, h1, h2, t.x) - center) + v * (chunkHeight(h0, h1, h2, t.y) - center) + w * (chunkHeight(h0, h1, h2, t.z) - center);
                    placement = vec4(position.xy + local, position.z + z, visibility(position.xy + local));
                    return;
                }
            }
            placement = vec4(0.0);
        }
    ";

    // OpenGL ES 3.0 needs a fragment shader; nothing is drawn (rasterizer discard)
    private string fsText = "
        #version 330 core
        precision highp float;
        layout(location = 0) out vec4 frag_color;
        void main()
        {
            frag_color = vec4(0.0);
        }
    ";

    GLuint shaderProgram, vertexShader, fragmentShader;
    GLint mapLoc, mapColumnsLoc, mapRowsLoc, mapNLoc, mapMLoc, displacementLoc, chunksLoc, numChunksLoc, fadeCenterLoc, fadeRangeLoc;

    enum mapUnit = 0, displacementUnit = 1, chunksUnit = 2;

    this(Owner o)
    {
        super(o);
        GLuint compile(GLenum type, string source, string name)
        {
            auto shader = glCreateShader(type);
            const(char)* ptr = source.ptr;
            GLint len = cast(GLint)source.length;
            glShaderSource(shader, 1, &ptr, &len);
            glCompileShader(shader);
            GLint success = 0;
            glGetShaderiv(shader, GL_COMPILE_STATUS, &success);
            if (!success)
            {
                char[1000] log = 0;
                GLint logSize = 0;
                glGetShaderInfoLog(shader, 999, &logSize, log.ptr);
                writeln(name, " shader error (WidgetPlacementProgram):");
                writeln(log[0 .. logSize]);
            }
            return shader;
        }
        vertexShader = compile(GL_VERTEX_SHADER, vsText, "vertex");
        fragmentShader = compile(GL_FRAGMENT_SHADER, fsText, "fragment");
        shaderProgram = glCreateProgram();
        glAttachShader(shaderProgram, vertexShader);
        glAttachShader(shaderProgram, fragmentShader);
        static immutable(char)* varying = "placement";
        glTransformFeedbackVaryings(shaderProgram, 1, &varying, GL_INTERLEAVED_ATTRIBS);
        glLinkProgram(shaderProgram);
        GLint linked = 0;
        glGetProgramiv(shaderProgram, GL_LINK_STATUS, &linked);
        if (!linked)
        {
            char[1000] log = 0;
            GLint logSize = 0;
            glGetProgramInfoLog(shaderProgram, 999, &logSize, log.ptr);
            writeln("link error (WidgetPlacementProgram):");
            writeln(log[0 .. logSize]);
        }
        mapLoc = glGetUniformLocation(shaderProgram, "map");
        mapColumnsLoc = glGetUniformLocation(shaderProgram, "mapColumns");
        mapRowsLoc = glGetUniformLocation(shaderProgram, "mapRows");
        mapNLoc = glGetUniformLocation(shaderProgram, "mapN");
        mapMLoc = glGetUniformLocation(shaderProgram, "mapM");
        displacementLoc = glGetUniformLocation(shaderProgram, "displacement");
        chunksLoc = glGetUniformLocation(shaderProgram, "chunks");
        numChunksLoc = glGetUniformLocation(shaderProgram, "numChunks");
        fadeCenterLoc = glGetUniformLocation(shaderProgram, "fadeCenter");
        fadeRangeLoc = glGetUniformLocation(shaderProgram, "fadeRange");
    }

    ~this()
    {
        glDeleteProgram(shaderProgram);
        glDeleteShader(vertexShader);
        glDeleteShader(fragmentShader);
    }

    // compute the positions of the widgets of buffer into buffer.placementVbo; with a fadeRange, they fade out with the
    // horizontal distance from fadeCenter
    void run(WidgetInstanceBuffer buffer, ParticleTable map, int mapColumns, int mapRows, int mapN, int mapM,
             GLuint displacementTexture, ParticleTable chunks, int numChunks, Vector2f fadeCenter = Vector2f(0.0f, 0.0f), float fadeRange = 0.0f)
    {
        run(buffer.computeVao, buffer.placementVbo, buffer.count, map, mapColumns, mapRows, mapN, mapM, displacementTexture, chunks, numChunks, fadeCenter, fadeRange);
    }
    // the same for static objects (the ground under them; their height above it is added when drawing)
    void run(StaticInstanceBuffer buffer, ParticleTable map, int mapColumns, int mapRows, int mapN, int mapM,
             GLuint displacementTexture, ParticleTable chunks, int numChunks)
    {
        run(buffer.computeVao, buffer.placementVbo, buffer.count, map, mapColumns, mapRows, mapN, mapM, displacementTexture, chunks, numChunks, Vector2f(0.0f, 0.0f), 0.0f);
    }
    private void run(GLuint computeVao, GLuint placementVbo, int count, ParticleTable map, int mapColumns, int mapRows,
                     int mapN, int mapM, GLuint displacementTexture, ParticleTable chunks, int numChunks, Vector2f fadeCenter, float fadeRange)
    {
        if (!count) return;
        glUseProgram(shaderProgram);
        map.bind(mapUnit); glUniform1i(mapLoc, mapUnit);
        glUniform1i(mapColumnsLoc, mapColumns);
        glUniform1i(mapRowsLoc, mapRows);
        glUniform1i(mapNLoc, mapN);
        glUniform1i(mapMLoc, mapM);
        glActiveTexture(GL_TEXTURE0 + displacementUnit);
        glBindTexture(GL_TEXTURE_2D, displacementTexture);
        glUniform1i(displacementLoc, displacementUnit);
        chunks.bind(chunksUnit); glUniform1i(chunksLoc, chunksUnit);
        glUniform1i(numChunksLoc, numChunks);
        glUniform2f(fadeCenterLoc, fadeCenter.x, fadeCenter.y);
        glUniform1f(fadeRangeLoc, fadeRange);

        glEnable(GL_RASTERIZER_DISCARD);
        glBindBufferBase(GL_TRANSFORM_FEEDBACK_BUFFER, 0, placementVbo);
        glBindVertexArray(computeVao);
        glBeginTransformFeedback(GL_POINTS);
        glDrawArrays(GL_POINTS, 0, count);
        glEndTransformFeedback();
        glBindVertexArray(0);
        glBindBufferBase(GL_TRANSFORM_FEEDBACK_BUFFER, 0, 0);
        glDisable(GL_RASTERIZER_DISCARD);

        static foreach (unit; [chunksUnit, displacementUnit, mapUnit])
        {
            glActiveTexture(GL_TEXTURE0 + unit);
            glBindTexture(GL_TEXTURE_2D, 0);
        }
        glActiveTexture(GL_TEXTURE0);
        glUseProgram(0);
    }
}
