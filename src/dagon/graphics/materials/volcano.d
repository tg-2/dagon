/*
 * Volcano (sacengine SacVolcanoLava, SacVolcanoCloud, SacVolcanoSpatter): surfaces of revolution. The height and the
 * radius are cubic Bezier curves with the control points knots (height, radius); ring i of numRings+1 has the curve
 * parameter start + (1 - start) * i / numRings. The meshes are static grids, the vertex shader computes the positions
 * relative to center. The spatter lies on the terrain: its heights are above the terrain (ObjectState.getHeight,
 * terrainHeightGlsl) at the vertex.
 *
 * Vertex attributes: va_Vertex = (segment j, ring i, 0), va_Texcoord = texture coordinates within the texture frame.
 */
module dagon.graphics.materials.volcano;

import dlib.math.vector;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.materials.terrainShadeless;
import dagon.graphics.widgets: terrainHeightGlsl;

class VolcanoBackend: TerrainShadelessBackend
{
    private string volcanoVsText = "
        #version 330 core
        precision highp float;
        precision highp int;
        precision highp sampler2D;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 2) in vec2 va_Texcoord;

        out vec2 texCoord;

        uniform mat4 modelViewMatrix;
        uniform mat4 projectionMatrix;

" ~ terrainHeightGlsl ~ "
        uniform vec3 center;
        uniform vec2 knots[4];     // height, radius
        uniform float start;
        uniform bool onTerrain;
        uniform float numSegments;
        uniform float numRings;
        uniform vec4 textureFrame; // offset, size

        void main()
        {
            float t = start + (1.0 - start) * (va_Vertex.y / numRings), b = 1.0 - t;
            vec2 point = b*b*b*knots[0] + 3.0*b*b*t*knots[1] + 3.0*b*t*t*knots[2] + t*t*t*knots[3];
            float phi = 1.5707963 + 6.2831853 * va_Vertex.x / numSegments;
            vec3 position = vec3(point.y * vec2(cos(phi), sin(phi)), point.x);
            if (onTerrain) position.z += terrainHeight(center.xy + position.xy) - center.z;
            texCoord = textureFrame.xy + textureFrame.zw * va_Texcoord;
            gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0);
        }
    ";

    override string vertexShaderSrc() { return volcanoVsText; }

    GLint centerLoc, knotsLoc, startLoc, onTerrainLoc, numSegmentsLoc, numRingsLoc, textureFrameLoc;

    this(Owner o)
    {
        super(o);
        centerLoc = glGetUniformLocation(shaderProgram, "center");
        knotsLoc = glGetUniformLocation(shaderProgram, "knots");
        startLoc = glGetUniformLocation(shaderProgram, "start");
        onTerrainLoc = glGetUniformLocation(shaderProgram, "onTerrain");
        numSegmentsLoc = glGetUniformLocation(shaderProgram, "numSegments");
        numRingsLoc = glGetUniformLocation(shaderProgram, "numRings");
        textureFrameLoc = glGetUniformLocation(shaderProgram, "textureFrame");
    }

    // (the backend is bound) one surface; onTerrain requires setTerrain
    void setVolcano(Vector3f center, ref const(Vector2f)[4] knots, float start, bool onTerrain, int numSegments,
                    int numRings, Vector4f textureFrame)
    {
        glUniform3fv(centerLoc, 1, center.arrayof.ptr);
        glUniform2fv(knotsLoc, 4, knots[0].arrayof.ptr);
        glUniform1f(startLoc, start);
        glUniform1i(onTerrainLoc, onTerrain);
        glUniform1f(numSegmentsLoc, numSegments);
        glUniform1f(numRingsLoc, numRings);
        glUniform4fv(textureFrameLoc, 1, textureFrame.arrayof.ptr);
    }
}
