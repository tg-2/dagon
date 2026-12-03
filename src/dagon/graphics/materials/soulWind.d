/*
 * Soul Wind (sacengine SacSoulWind): the two surfaces are static grids and the vertex shader computes the positions
 * that the CPU used to compute every frame from the time (frame * 0.045). Layer 0 is the lower funnel, layer 1 the
 * upper one; both follow the same swaying axis (a cubic in the height parameter v) and twist each ring separately.
 * The fragment shader is the one of ShadelessColorBackend.
 *
 * Vertex attributes: va_Vertex = (column, row, 0); texcoords and colors static.
 */
module dagon.graphics.materials.soulWind;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.materials.shadeless: ShadelessColorBackend;

class SoulWindBackend: ShadelessColorBackend
{
    private string soulWindVsText = "
        #version 330 core
        precision highp float;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 2) in vec2 va_Texcoord;
        layout (location = 3) in vec4 va_Color;

        out vec2 texCoord;
        out vec4 vertexColor;

        uniform mat4 modelViewMatrix;
        uniform mat4 projectionMatrix;

        uniform int layer;
        uniform float time;
        uniform float columns;
        uniform float rows;

        float cubic(float a, float b, float c, float d, float t)
        {
            float q = 1.0 - t;
            return q*q*q*a + 3.0*q*q*t*b + 3.0*q*t*t*c + t*t*t*d;
        }

        void main()
        {
            float u = va_Vertex.x / columns;
            float t = va_Vertex.y / (rows - 1.0);
            float height, radius, v, twist;
            if (layer == 0)
            {
                height = cubic(0.10, 0.35, 1.10, 1.50, t);
                radius = cubic(0.15, 0.18, 0.80, 1.00, t);
                v = 0.5 * t;
                twist = 2.2 * t;
            }
            else
            {
                height = cubic(1.50, 1.95, 2.55, 3.00, t);
                radius = cubic(1.00, 1.18, 1.65, 2.00, t);
                v = 0.5 + 0.5 * t;
                twist = 2.2 * (1.0 + t);
            }
            float cx = cubic(0.0, 0.85 * sin(time * 0.72 + 0.3), -1.25 * sin(time * 0.72 + 0.9), 0.80 * sin(time * 0.72 + 1.8), v);
            float cy = cubic(0.0, 0.85 * cos(time * 0.64 + 0.3), -1.25 * cos(time * 0.64 + 0.9), 0.80 * cos(time * 0.64 + 1.8), v);
            float angle = 6.2831853 * u + time * 6.0 + twist; // (each ring twisted separately)
            texCoord = va_Texcoord;
            vertexColor = va_Color;
            gl_Position = projectionMatrix * modelViewMatrix * vec4(cx + sin(angle) * radius, cy + cos(angle) * radius, height, 1.0);
        }
    ";

    override string vertexShaderSrc() { return soulWindVsText; }

    GLint layerLoc, timeLoc, columnsLoc, rowsLoc;

    this(Owner o)
    {
        super(o);
        layerLoc = glGetUniformLocation(shaderProgram, "layer");
        timeLoc = glGetUniformLocation(shaderProgram, "time");
        columnsLoc = glGetUniformLocation(shaderProgram, "columns");
        rowsLoc = glGetUniformLocation(shaderProgram, "rows");
    }

    // (the backend is bound)
    void setSoulWind(int layer, float time, int columns, int rows)
    {
        glUniform1i(layerLoc, layer);
        glUniform1f(timeLoc, time);
        glUniform1f(columnsLoc, columns);
        glUniform1f(rowsLoc, rows);
    }
}
