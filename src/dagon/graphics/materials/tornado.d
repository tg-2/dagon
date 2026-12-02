/*
 * Tornado (sacengine SacTornado): the meshes are static grids and the vertex shader computes the positions that the
 * CPU used to compute every frame. The axis and the radius are two cubic Bezier segments (control points 0-3 and
 * 3-6); the outer surface (part 0) follows the first segment, the inner surface (part 1) the second one, and the edge
 * strip (part 2) the second one, turned towards the camera. Positions are relative to axisPoints[0]; the model
 * transformation is set as before (setTransformation). The fragment shader is the one of ShadelessColorBackend.
 *
 * Vertex attributes: parts 0 and 1: va_Vertex = (segment k, ring r, 0), texcoords and colors static;
 * part 2: va_Vertex = (ring i, corner 0..3, 0), colors static, texcoords computed (they depend on the edge frame).
 */
module dagon.graphics.materials.tornado;

import dlib.math.vector;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.rc;
import dagon.graphics.material;
import dagon.graphics.materials.generic;
import dagon.graphics.materials.shadeless: ShadelessColorBackend;

class TornadoBackend: ShadelessColorBackend
{
    private string tornadoVsText = "
        #version 330 core
        precision highp float;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 2) in vec2 va_Texcoord;
        layout (location = 3) in vec4 va_Color;

        out vec2 texCoord;
        out vec4 vertexColor;

        uniform mat4 modelViewMatrix;
        uniform mat4 projectionMatrix;

        uniform int part;
        uniform vec3 axisPoints[7];
        uniform float radii[7];
        uniform float spinPhase;
        uniform float numSegments;
        uniform float numRings;
        uniform vec3 cameraPosition;
        uniform vec2 cameraRight; // normalized
        uniform vec2 edgeU;       // texture coordinates u of the edge frame

        vec3 bezierPoint(int s, float t)
        {
            float u = t, w = 1.0 - t;
            return w*w*w*axisPoints[s] + 3.0*w*w*u*axisPoints[s+1] + 3.0*w*u*u*axisPoints[s+2] + u*u*u*axisPoints[s+3];
        }

        float bezierRadius(int s, float t)
        {
            float u = t, w = 1.0 - t;
            return w*w*w*radii[s] + 3.0*w*w*u*radii[s+1] + 3.0*w*u*u*radii[s+2] + u*u*u*radii[s+3];
        }

        void main()
        {
            vec3 local;
            texCoord = va_Texcoord;
            if (part < 2)
            {
                float k = va_Vertex.x, r = va_Vertex.y;
                float t = r / (numRings - 1.0);
                int s = part == 0 ? 0 : 3;
                vec3 center = bezierPoint(s, t);
                float radius = bezierRadius(s, t);
                float theta = spinPhase - k * (6.2831853 / (numSegments - 1.0)); // (one turn, backwards)
                local = center + radius * vec3(sin(theta), cos(theta), 0.0) - axisPoints[0];
            }
            else
            {
                float i = va_Vertex.x;
                int corner = int(va_Vertex.y + 0.5);
                float t = (i + 2.0) / (numRings - 1.0);
                vec3 center = bezierPoint(3, t);
                float radius = bezierRadius(3, t);
                vec2 nd = normalize(center.xy - cameraPosition.xy);
                vec2 f = 0.5 * vec2(nd.y + cameraRight.x, -nd.x + cameraRight.y);
                float side = corner == 0 ? 0.9 : corner == 1 ? 2.0 : corner == 2 ? -2.0 : -0.9;
                local = center - axisPoints[0] + side * radius * vec3(f, 0.0);
                texCoord = vec2(corner == 0 || corner == 3 ? edgeU.x : edgeU.y, 1.0 - t);
            }
            vertexColor = va_Color;
            gl_Position = projectionMatrix * modelViewMatrix * vec4(local, 1.0);
        }
    ";

    override string vertexShaderSrc() { return tornadoVsText; }

    GLint partLoc, axisPointsLoc, radiiLoc, spinPhaseLoc, numSegmentsLoc, numRingsLoc;
    GLint cameraPositionLoc, cameraRightLoc, edgeULoc;

    this(Owner o)
    {
        super(o);
        partLoc = glGetUniformLocation(shaderProgram, "part");
        axisPointsLoc = glGetUniformLocation(shaderProgram, "axisPoints");
        radiiLoc = glGetUniformLocation(shaderProgram, "radii");
        spinPhaseLoc = glGetUniformLocation(shaderProgram, "spinPhase");
        numSegmentsLoc = glGetUniformLocation(shaderProgram, "numSegments");
        numRingsLoc = glGetUniformLocation(shaderProgram, "numRings");
        cameraPositionLoc = glGetUniformLocation(shaderProgram, "cameraPosition");
        cameraRightLoc = glGetUniformLocation(shaderProgram, "cameraRight");
        edgeULoc = glGetUniformLocation(shaderProgram, "edgeU");
    }

    // (the backend is bound) part: 0 outer surface, 1 inner surface, 2 edge strip
    void setTornado(int part, ref Vector3f[7] axisPoints, ref float[7] radii, float spinPhase, int numSegments,
                    int numRings, Vector3f cameraPosition, Vector2f cameraRight, Vector2f edgeU)
    {
        glUniform1i(partLoc, part);
        glUniform3fv(axisPointsLoc, 7, axisPoints[0].arrayof.ptr);
        glUniform1fv(radiiLoc, 7, radii.ptr);
        glUniform1f(spinPhaseLoc, spinPhase);
        glUniform1f(numSegmentsLoc, numSegments);
        glUniform1f(numRingsLoc, numRings);
        glUniform3fv(cameraPositionLoc, 1, cameraPosition.arrayof.ptr);
        glUniform2fv(cameraRightLoc, 1, cameraRight.arrayof.ptr);
        glUniform2fv(edgeULoc, 1, edgeU.arrayof.ptr);
    }
}
