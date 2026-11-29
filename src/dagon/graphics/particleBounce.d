/*
 * Positions of particles that bump off the ground, computed on the GPU with a transform feedback pass
 * (one point per particle) into ParticleInstanceBuffer.bouncedVbo, which the draw pass of ParticleInstancedBackend
 * reads. The algorithm is the analytic one of sacengine's eachEmitterParticle: the path between two bounces is a
 * parabola, the grid cells along its horizontal projection are visited in order and the first step below the ground
 * is found by solving a quadratic for each triangle. The terrain is the one recorded by the particle emitter (one
 * recorded terrain for each interval of steps), the map outside of the recorded rectangle.
 * OpenGL 3.3 core, using only features that are also in OpenGL ES 3.0 / WebGL 2.
 */
module dagon.graphics.particleBounce;

import std.stdio;
import std.conv: to;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.particleInstances;

class ParticleBounceProgram: Owner
{
    enum tableWidth = to!string(particleTableWidth);
    enum maxBounces = 1024; // per particle and frame (each bounce takes at least one step, so at most age)
    enum maxCells = 256;  // grid cells visited per search (the loop ends at the last step)

    private string vsText = "
        #version 330 core
        precision highp float;
        precision highp int;
        precision highp sampler2D;

        layout (location = 0) in vec4 ia_PositionScale; // initial position, scale
        layout (location = 1) in vec4 ia_VelocityExtra; // velocity per second
        layout (location = 2) in ivec4 ia_Ints;         // birth frame, lifetime, animation frame, flags
        layout (location = 3) in vec4 ia_Extra;

        uniform int now;
        uniform float updateFPS;
        uniform float gravity;      // change of velocity.z per frame
        uniform sampler2D map;      // entry j*mapColumns+i: height (x) and edge (y) of vertex (i,j), edges as they are now
        uniform int mapColumns;
        uniform int mapRows;
        uniform int mapN;           // cells (i,j) exist for 0<=i, i+1<mapN, 0<=j, j+1<mapM (as SacMap.getTrianglesWith)
        uniform int mapM;
        uniform sampler2D slots;    // entry 2s: i0, j0, width, height of the recorded rectangle of terrain history s
                                    // entry 2s+1: number of recorded terrains, highest recorded ground, first entry in runs
        uniform sampler2D runs;     // entry r: first frame of a recorded terrain, its offset in terrain
        uniform sampler2D terrain;  // entry offset+(j-j0)*width+(i-i0): displacement (x) and edge (y) of vertex (i,j)

        out vec4 bouncedPosition;   // w = 1: computed

        const int noHit = 2147483647;
        const float infinity = 1e30;

        vec4 entry(sampler2D table, int k)
        {
            return texelFetch(table, ivec2(k % " ~ tableWidth ~ ", k / " ~ tableWidth ~ "), 0);
        }

        // the recorded terrain in use
        int ti0, tj0, tw, th, toffset;

        bool recorded(int j, int i)
        {
            return i >= ti0 && i < ti0 + tw && j >= tj0 && j < tj0 + th;
        }
        vec4 mapVertex(int j, int i)
        {
            return entry(map, clamp(j, 0, mapRows - 1) * mapColumns + clamp(i, 0, mapColumns - 1));
        }
        bool edge(int j, int i)
        {
            if (recorded(j, i)) return entry(terrain, toffset + (j - tj0) * tw + (i - ti0)).y != 0.0;
            return mapVertex(j, i).y != 0.0;
        }
        float height(int j, int i) // map height and recorded displacement (0 outside of the rectangle)
        {
            float h = mapVertex(j, i).x;
            if (recorded(j, i)) h += entry(terrain, toffset + (j - tj0) * tw + (i - ti0)).x;
            return h;
        }

        // corners of a cell: 0=(i,j), 1=(i+1,j), 2=(i+1,j+1), 3=(i,j+1); a triangle is a cell without one corner
        ivec2 corner(int k)
        {
            return ivec2((k == 1 || k == 2) ? 1 : 0, (k == 2 || k == 3) ? 1 : 0);
        }
        int triangleCorner(int missing, int v) // in the order of SacMap.getTrianglesWith
        {
            if (missing == 3) return v;                                 // [0,1,2]
            if (missing == 0) return v + 1;                             // [1,2,3]
            if (missing == 1) return v == 0 ? 2 : (v == 1 ? 3 : 0);    // [2,3,0]
            return v == 2 ? 3 : v;                                      // [0,1,3]
        }
        // plane z = h + gx*fx + gy*fy over the cell, fx, fy in tiles (as SacMap.getCellPlane)
        vec3 cellPlane(int ci, int cj, int missing)
        {
            float h0 = height(cj, ci), h1 = height(cj, ci + 1), h2 = height(cj + 1, ci + 1), h3 = height(cj + 1, ci);
            if (missing == 3) return vec3(h0, h1 - h0, h2 - h1);
            if (missing == 1) return vec3(h0, h2 - h3, h3 - h0);
            if (missing == 0) return vec3(h2 - (h2 - h3) - (h2 - h1), h2 - h3, h2 - h1);
            return vec3(h0, h1 - h0, h3 - h0);
        }
        float planeHeight(vec3 plane, int ci, int cj, vec2 xy)
        {
            return plane.x + plane.y * (xy.x - 10.0 * float(ci)) * 0.1 + plane.z * (xy.y - 10.0 * float(cj)) * 0.1;
        }

        // first step n in [ka,kb] inside the triangle at which the particle is below the ground
        int searchTriangle(int ci, int cj, int missing, vec3 p, float dx, float dy, float A, float Bz, int ka, int kb, out vec3 plane)
        {
            plane = vec3(0.0);
            float lo = float(ka), hi = float(kb);
            for (int k = 0; k < 3; k++) // clip to the steps inside the triangle
            {
                ivec2 oa = corner(triangleCorner(missing, k)), ob = corner(triangleCorner(missing, (k + 1) % 3));
                vec2 a = 10.0 * vec2(float(ci + oa.x), float(cj + oa.y)), b = 10.0 * vec2(float(ci + ob.x), float(cj + ob.y));
                float c0 = (a.x - p.x) * (b.y - p.y) - (a.y - p.y) * (b.x - p.x);
                float x1 = p.x + dx, y1 = p.y + dy;
                float c1 = (a.x - x1) * (b.y - y1) - (a.y - y1) * (b.x - x1) - c0;
                if (c1 == 0.0) { if (c0 < 0.0) return noHit; }
                else if (c1 > 0.0) lo = max(lo, -c0 / c1);
                else hi = min(hi, -c0 / c1);
            }
            int na = max(ka, int(ceil(lo - 1e-6))), nb = min(kb, int(floor(hi + 1e-6)));
            if (na > nb) return noHit;
            plane = cellPlane(ci, cj, missing);
            // q(n) = z(n) - height(n) = C + B1*n + A*n*n
            float h0 = planeHeight(plane, ci, cj, p.xy);
            float h1 = planeHeight(plane, ci, cj, p.xy + vec2(dx, dy)) - h0;
            float C = p.z - h0, B1 = Bz - h1;
            if (C + B1 * float(na) + A * float(na) * float(na) < 0.0) return na;
            int n;
            if (A == 0.0)
            {
                if (B1 >= 0.0) return noHit;
                n = int(floor(-C / B1)) + 1;
            }
            else // A<0 and q(na)>=0: the next negative value is after the larger root
            {
                float disc = max(0.0, B1 * B1 - 4.0 * A * C);
                n = int(floor((-B1 - sqrt(disc)) / (2.0 * A))) + 1;
            }
            n = max(n, na);
            if (n - 1 > na && C + B1 * float(n - 1) + A * float(n - 1) * float(n - 1) < 0.0) n--;
            if (n <= nb && !(C + B1 * float(n) + A * float(n) * float(n) < 0.0)) n++;
            if (n > nb || !(C + B1 * float(n) + A * float(n) * float(n) < 0.0)) return noHit;
            return n;
        }

        // first step n in [n0,n1] after (p,v) at which the particle is below the ground
        int firstHit(vec3 p, vec3 v, int n0, int n1, out vec3 plane, out ivec2 cell)
        {
            plane = vec3(0.0);
            cell = ivec2(0);
            float dx = v.x / updateFPS, dy = v.y / updateFPS;
            float A = -0.5 * gravity / updateFPS, Bz = v.z / updateFPS + 0.5 * gravity / updateFPS;
            float t = float(n0);
            int i = int(floor((p.x + t * dx) / 10.0)), j = int(floor((p.y + t * dy) / 10.0));
            for (int guard = 0; guard < " ~ to!string(maxCells) ~ "; guard++) // the cells along the path, in order
            {
                float tx = dx > 0.0 ? (10.0 * float(i + 1) - p.x) / dx : dx < 0.0 ? (10.0 * float(i) - p.x) / dx : infinity;
                float ty = dy > 0.0 ? (10.0 * float(j + 1) - p.y) / dy : dy < 0.0 ? (10.0 * float(j) - p.y) / dy : infinity;
                float tEnd = min(min(tx, ty), float(n1));
                int ka = max(n0, int(ceil(t))), kb = min(n1, int(floor(tEnd)));
                if (ka <= kb && i >= 0 && i + 1 < mapN && j >= 0 && j + 1 < mapM)
                {
                    // the triangles of the cell, as SacMap.getTrianglesWith
                    bool e0 = edge(j, i), e1 = edge(j, i + 1), e2 = edge(j + 1, i + 1), e3 = edge(j + 1, i);
                    int missing0 = -1, missing1 = -1;
                    if (!e0) { if (!e2 && !e1) missing0 = 3; }
                    else if (!e1 && !e2 && !e3) missing0 = 0;
                    if (!e2) { if (!e0 && !e3) missing1 = 1; }
                    else if (!e0 && !e1 && !e3) missing1 = 2;
                    int hit = noHit;
                    vec3 trianglePlane;
                    if (missing0 != -1)
                    {
                        int h = searchTriangle(i, j, missing0, p, dx, dy, A, Bz, ka, kb, trianglePlane);
                        if (h < hit) { hit = h; plane = trianglePlane; }
                    }
                    if (missing1 != -1)
                    {
                        int h = searchTriangle(i, j, missing1, p, dx, dy, A, Bz, ka, kb, trianglePlane);
                        if (h < hit) { hit = h; plane = trianglePlane; }
                    }
                    if (hit != noHit) { cell = ivec2(i, j); return hit; }
                }
                if (tEnd >= float(n1)) break;
                if (tx <= ty) i += dx > 0.0 ? 1 : -1;
                if (ty <= tx) j += dy > 0.0 ? 1 : -1;
                t = tEnd;
            }
            return noHit;
        }

        vec3 stepped(vec3 p, vec3 v, float n)
        {
            return vec3(p.x + n * v.x / updateFPS, p.y + n * v.y / updateFPS, p.z + n * v.z / updateFPS - gravity / updateFPS * (0.5 * n * (n - 1.0)));
        }

        void main()
        {
            int birth = ia_Ints.x;
            int age = now - birth;
            int flags = ia_Ints.w;
            int slot = (flags >> 9) - 1;
            if ((flags & 3) != 0 || slot < 0 || age < 0 || age > ia_Ints.y)
            {
                bouncedPosition = vec4(0.0);
                return;
            }
            vec4 rectangle = entry(slots, 2 * slot);
            vec4 info = entry(slots, 2 * slot + 1);
            ti0 = int(rectangle.x); tj0 = int(rectangle.y); tw = int(rectangle.z); th = int(rectangle.w);
            toffset = 0;
            int numRuns = int(info.x);
            float maxGround = info.y; // particles above it cannot hit the ground
            int firstRun = int(info.z);
            vec3 position = ia_PositionScale.xyz, velocity = ia_VelocityExtra.xyz;
            int s = 0; // steps until (position,velocity)
            for (int bounce = 0; bounce < " ~ to!string(maxBounces) ~ "; bounce++)
            {
                if (s >= age) break;
                int n1 = age - s;
                if (stepped(position, velocity, 1.0).z >= maxGround && stepped(position, velocity, float(n1)).z >= maxGround) break; // z is concave in n
                // one interval of steps for each recorded terrain
                int hit = noHit;
                vec3 plane;
                ivec2 cell;
                for (int k = 0; k < numRuns; k++)
                {
                    vec4 run = entry(runs, firstRun + k);
                    int lo = k == 0 ? 1 : max(1, int(run.x) - birth - s);
                    int hi = k + 1 < numRuns ? min(n1, int(entry(runs, firstRun + k + 1).x) - 1 - birth - s) : n1;
                    if (lo > hi) continue;
                    toffset = int(run.y);
                    hit = firstHit(position, velocity, lo, hi, plane, cell);
                    if (hit != noHit) break;
                }
                if (hit == noHit) break;
                position = stepped(position, velocity, float(hit));
                velocity.z -= float(hit) * gravity;
                position.z = 2.0 * planeHeight(plane, cell.x, cell.y, position.xy) - position.z;
                velocity.z = -velocity.z;
                s += hit;
            }
            bouncedPosition = vec4(stepped(position, velocity, float(age - s)), 1.0);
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

    string vertexShaderSrc() { return vsText; }
    string fragmentShaderSrc() { return fsText; }

    GLuint shaderProgram, vertexShader, fragmentShader;
    GLint nowLoc, updateFPSLoc, gravityLoc;
    GLint mapLoc, mapColumnsLoc, mapRowsLoc, mapNLoc, mapMLoc;
    GLint slotsLoc, runsLoc, terrainLoc;

    enum mapUnit = 0, slotsUnit = 1, runsUnit = 2, terrainUnit = 3;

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
                writeln(name, " shader error (ParticleBounceProgram):");
                writeln(log[0 .. logSize]);
            }
            return shader;
        }
        vertexShader = compile(GL_VERTEX_SHADER, vsText, "vertex");
        fragmentShader = compile(GL_FRAGMENT_SHADER, fsText, "fragment");
        shaderProgram = glCreateProgram();
        glAttachShader(shaderProgram, vertexShader);
        glAttachShader(shaderProgram, fragmentShader);
        static immutable(char)* varying = "bouncedPosition";
        glTransformFeedbackVaryings(shaderProgram, 1, &varying, GL_INTERLEAVED_ATTRIBS);
        glLinkProgram(shaderProgram);
        GLint linked = 0;
        glGetProgramiv(shaderProgram, GL_LINK_STATUS, &linked);
        if (!linked)
        {
            char[1000] log = 0;
            GLint logSize = 0;
            glGetProgramInfoLog(shaderProgram, 999, &logSize, log.ptr);
            writeln("link error (ParticleBounceProgram):");
            writeln(log[0 .. logSize]);
        }
        nowLoc = glGetUniformLocation(shaderProgram, "now");
        updateFPSLoc = glGetUniformLocation(shaderProgram, "updateFPS");
        gravityLoc = glGetUniformLocation(shaderProgram, "gravity");
        mapLoc = glGetUniformLocation(shaderProgram, "map");
        mapColumnsLoc = glGetUniformLocation(shaderProgram, "mapColumns");
        mapRowsLoc = glGetUniformLocation(shaderProgram, "mapRows");
        mapNLoc = glGetUniformLocation(shaderProgram, "mapN");
        mapMLoc = glGetUniformLocation(shaderProgram, "mapM");
        slotsLoc = glGetUniformLocation(shaderProgram, "slots");
        runsLoc = glGetUniformLocation(shaderProgram, "runs");
        terrainLoc = glGetUniformLocation(shaderProgram, "terrain");
    }

    ~this()
    {
        glDeleteProgram(shaderProgram);
        glDeleteShader(vertexShader);
        glDeleteShader(fragmentShader);
    }

    // compute the positions of the count instances of buffer into buffer.bouncedVbo
    void run(ParticleInstanceBuffer buffer, int count, int now, float updateFPS, float gravity,
             ParticleTable map, int mapColumns, int mapRows, int mapN, int mapM,
             ParticleTable slots, ParticleTable runs, ParticleTable terrain)
    {
        if (count <= 0) return;
        buffer.prepareBounced(count);
        glUseProgram(shaderProgram);
        glUniform1i(nowLoc, now);
        glUniform1f(updateFPSLoc, updateFPS);
        glUniform1f(gravityLoc, gravity);
        map.bind(mapUnit); glUniform1i(mapLoc, mapUnit);
        glUniform1i(mapColumnsLoc, mapColumns);
        glUniform1i(mapRowsLoc, mapRows);
        glUniform1i(mapNLoc, mapN);
        glUniform1i(mapMLoc, mapM);
        slots.bind(slotsUnit); glUniform1i(slotsLoc, slotsUnit);
        runs.bind(runsUnit); glUniform1i(runsLoc, runsUnit);
        terrain.bind(terrainUnit); glUniform1i(terrainLoc, terrainUnit);

        glEnable(GL_RASTERIZER_DISCARD);
        glBindBufferBase(GL_TRANSFORM_FEEDBACK_BUFFER, 0, buffer.bouncedVbo);
        glBindVertexArray(buffer.computeVao);
        glBeginTransformFeedback(GL_POINTS);
        glDrawArrays(GL_POINTS, 0, count);
        glEndTransformFeedback();
        glBindVertexArray(0);
        glBindBufferBase(GL_TRANSFORM_FEEDBACK_BUFFER, 0, 0);
        glDisable(GL_RASTERIZER_DISCARD);

        static foreach (unit; [terrainUnit, runsUnit, slotsUnit, mapUnit])
        {
            glActiveTexture(GL_TEXTURE0 + unit);
            glBindTexture(GL_TEXTURE_2D, 0);
        }
        glActiveTexture(GL_TEXTURE0);
        glUseProgram(0);
    }
}
