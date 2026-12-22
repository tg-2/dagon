/*
 * Frozen Ground (sacengine SacFrozenGround): the mesh is a static grid of rings and the vertex shader computes the
 * positions that the CPU used to compute every frame: ring i of numRings+1 has the radius between innerRadius and
 * outerRadius, each vertex lies on the terrain (ObjectState.getHeight, terrainHeightGlsl) plus floatHeight.
 * The texture coordinate v depends on the radius; u is static. The fragment shader is the one of ShadelessBackend.
 *
 * Vertex attributes: va_Vertex = (segment j, ring i, 0), va_Texcoord = (u, unused).
 */
module dagon.graphics.materials.frozenGround;

import dlib.math.vector;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.materials.terrainShadeless;
import dagon.graphics.widgets: terrainHeightGlsl;

class FrozenGroundBackend: TerrainShadelessBackend
{
    private string frozenGroundVsText = "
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
        uniform float innerRadius;
        uniform float outerRadius;
        uniform float maxRadius;
        uniform float floatHeight;
        uniform float numSegments; // u
        uniform float numRings;    // v
        uniform float repetitionsV;

        void main()
        {
            float j = va_Vertex.x, i = va_Vertex.y;
            float radius = (innerRadius * (numRings - i) + outerRadius * i) / numRings;
            float phi = 6.2831853 * j / numSegments;
            vec3 position = center + radius * vec3(cos(phi), sin(phi), 0.0);
            position.z = terrainHeight(position.xy) + floatHeight;
            texCoord = vec2(va_Texcoord.x, repetitionsV * radius / maxRadius);
            gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.0);
        }
    ";

    override string vertexShaderSrc() { return frozenGroundVsText; }

    GLint centerLoc, innerRadiusLoc, outerRadiusLoc, maxRadiusLoc, floatHeightLoc;
    GLint numSegmentsLoc, numRingsLoc, repetitionsVLoc;

    this(Owner o)
    {
        super(o);
        centerLoc = glGetUniformLocation(shaderProgram, "center");
        innerRadiusLoc = glGetUniformLocation(shaderProgram, "innerRadius");
        outerRadiusLoc = glGetUniformLocation(shaderProgram, "outerRadius");
        maxRadiusLoc = glGetUniformLocation(shaderProgram, "maxRadius");
        floatHeightLoc = glGetUniformLocation(shaderProgram, "floatHeight");
        numSegmentsLoc = glGetUniformLocation(shaderProgram, "numSegments");
        numRingsLoc = glGetUniformLocation(shaderProgram, "numRings");
        repetitionsVLoc = glGetUniformLocation(shaderProgram, "repetitionsV");
    }

    // (the backend is bound) one frozen ground
    void setFrozenGround(Vector3f center, float innerRadius, float outerRadius, float maxRadius, float floatHeight,
                         int numSegments, int numRings, int repetitionsV)
    {
        glUniform3fv(centerLoc, 1, center.arrayof.ptr);
        glUniform1f(innerRadiusLoc, innerRadius);
        glUniform1f(outerRadiusLoc, outerRadius);
        glUniform1f(maxRadiusLoc, maxRadius);
        glUniform1f(floatHeightLoc, floatHeight);
        glUniform1f(numSegmentsLoc, numSegments);
        glUniform1f(numRingsLoc, numRings);
        glUniform1f(repetitionsVLoc, repetitionsV);
    }
}
