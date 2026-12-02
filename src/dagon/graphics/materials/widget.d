/*
 * Backends for widgets drawn with instancing (see dagon.graphics.widgets): the vertex shader places each instance at
 * the position computed by WidgetPlacementProgram (attribute 4), rotated around the z axis (attribute 5).
 * WidgetBackend has the fragment shader of GeometryPassBackend (so subclasses can change it the same way),
 * WidgetShadowBackend the one of ShadowBackend, WidgetShadelessBackend the one of ShadelessBackend (transparent and
 * additive parts, e.g. of crystals, drawn in the transparent pass).
 * StaticBackend, StaticShadowBackend and StaticShadelessBackend do the same for static objects (buildings,
 * StaticInstanceBuffer): rotation, scale, height above the ground and information of each instance.
 * OpenGL 3.3 core, using only features that are also in OpenGL ES 3.0 / WebGL 2.
 */
module dagon.graphics.materials.widget;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.rc;
import dagon.graphics.material;
import dagon.graphics.materials.generic;
import dagon.graphics.gbuffer: GeometryPassBackend;
import dagon.graphics.shadow: ShadowBackend;
import dagon.graphics.materials.shadeless: ShadelessBackend;
import dagon.graphics.materials.meshInstanced: instanceInformationFragment;

// rotation of a model vertex around the z axis and translation to the computed position
enum widgetPlacementGLSL = "
        layout (location = 4) in vec4 ia_Placement; // position, w = 1: drawn
        layout (location = 5) in vec4 ia_Widget;    // x, y, rotation around the z axis, 0

        vec3 widgetRotate(vec3 v)
        {
            float c = cos(ia_Widget.z), s = sin(ia_Widget.z);
            return vec3(c * v.x - s * v.y, s * v.x + c * v.y, v.z);
        }
";

class WidgetBackend: GeometryPassBackend
{
    private string widgetVsText =
    "
        #version 330 core
        precision highp float;

        uniform mat4 viewMatrix;
        uniform mat4 projectionMatrix;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 1) in vec3 va_Normal;
        layout (location = 2) in vec2 va_Texcoord;
" ~ widgetPlacementGLSL ~ "
        out vec2 texCoord;
        out vec3 eyePosition;
        out vec3 eyeNormal;

        out vec4 blurPosition;
        out vec4 prevPosition;

        void main()
        {
            texCoord = va_Texcoord;
            if (ia_Placement.w < 0.5) // not on the ground: degenerate triangle
            {
                eyeNormal = vec3(0.0, 0.0, 1.0);
                eyePosition = vec3(0.0);
                blurPosition = prevPosition = gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
                return;
            }
            vec3 world = ia_Placement.xyz + widgetRotate(va_Vertex);
            eyeNormal = (viewMatrix * vec4(widgetRotate(va_Normal), 0.0)).xyz;
            vec4 pos = viewMatrix * vec4(world, 1.0);
            eyePosition = pos.xyz;
            gl_Position = projectionMatrix * pos;
            blurPosition = gl_Position;
            prevPosition = gl_Position; // widgets do not move (no velocity for motion blur)
        }
    ";

    override string vertexShaderSrc() { return widgetVsText; }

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

class WidgetShadowBackend: ShadowBackend
{
    private string widgetVsText =
    "
        #version 330 core
        precision highp float;

        uniform mat4 viewMatrix;
        uniform mat4 projectionMatrix;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 2) in vec2 va_Texcoord;
" ~ widgetPlacementGLSL ~ "
        out vec2 texCoord;

        void main()
        {
            texCoord = va_Texcoord;
            if (ia_Placement.w < 0.5)
            {
                gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
                return;
            }
            gl_Position = projectionMatrix * viewMatrix * vec4(ia_Placement.xyz + widgetRotate(va_Vertex), 1.0);
        }
    ";

    override string vertexShaderSrc() { return widgetVsText; }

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

class WidgetShadelessBackend: ShadelessBackend
{
    private string widgetVsText =
    "
        #version 330 core
        precision highp float;

        uniform mat4 viewMatrix;
        uniform mat4 projectionMatrix;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 2) in vec2 va_Texcoord;
" ~ widgetPlacementGLSL ~ "
        out vec2 texCoord;

        void main()
        {
            texCoord = va_Texcoord;
            if (ia_Placement.w < 0.5)
            {
                gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
                return;
            }
            gl_Position = projectionMatrix * viewMatrix * vec4(ia_Placement.xyz + widgetRotate(va_Vertex), 1.0);
        }
    ";

    override string vertexShaderSrc() { return widgetVsText; }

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

// static objects: model vertex v at staticOrigin() + rotation * (scale * v)
enum staticPlacementGLSL = "
        layout (location = 4) in vec4 ia_Placement;   // the ground under the object, w = 1: on the ground
        layout (location = 5) in vec4 ia_Position;    // x, y, height above the ground (z if absolute), absolute
        layout (location = 6) in vec4 ia_Rotation;    // quaternion x, y, z, w
        layout (location = 7) in vec4 ia_Scale;       // x: scale
        layout (location = 8) in vec4 ia_Information;

        vec3 staticRotate(vec3 v)
        {
            vec3 u = ia_Rotation.xyz;
            return v + 2.0 * cross(u, cross(u, v) + ia_Rotation.w * v);
        }
        bool staticDrawn()
        {
            return ia_Position.w > 0.5 || ia_Placement.w > 0.5;
        }
        vec3 staticWorld(vec3 v)
        {
            vec3 origin = ia_Position.w > 0.5 ? ia_Position.xyz : ia_Placement.xyz + vec3(0.0, 0.0, ia_Position.z);
            return origin + staticRotate(ia_Scale.x * v);
        }
";

class StaticBackend: GeometryPassBackend
{
    private string staticVsText =
    "
        #version 330 core
        precision highp float;

        uniform mat4 viewMatrix;
        uniform mat4 projectionMatrix;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 1) in vec3 va_Normal;
        layout (location = 2) in vec2 va_Texcoord;
" ~ staticPlacementGLSL ~ "
        out vec2 texCoord;
        out vec3 eyePosition;
        out vec3 eyeNormal;

        out vec4 blurPosition;
        out vec4 prevPosition;

        flat out vec4 instanceInformation;
        flat out float instanceHasInformation;

        void main()
        {
            texCoord = va_Texcoord;
            instanceInformation = ia_Information;
            instanceHasInformation = 1.0;
            if (!staticDrawn()) // not on the ground: degenerate triangle
            {
                eyeNormal = vec3(0.0, 0.0, 1.0);
                eyePosition = vec3(0.0);
                blurPosition = prevPosition = gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
                return;
            }
            eyeNormal = (viewMatrix * vec4(staticRotate(va_Normal), 0.0)).xyz;
            vec4 pos = viewMatrix * vec4(staticWorld(va_Vertex), 1.0);
            eyePosition = pos.xyz;
            gl_Position = projectionMatrix * pos;
            blurPosition = gl_Position;
            prevPosition = gl_Position; // static objects do not move (as with identity blur matrices)
        }
    ";

    override string vertexShaderSrc() { return staticVsText; }
    override string fragmentShaderSrc() { return instanceInformationFragment(super.fragmentShaderSrc()); }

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

class StaticShadowBackend: ShadowBackend
{
    private string staticVsText =
    "
        #version 330 core
        precision highp float;

        uniform mat4 viewMatrix;
        uniform mat4 projectionMatrix;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 2) in vec2 va_Texcoord;
" ~ staticPlacementGLSL ~ "
        out vec2 texCoord;

        void main()
        {
            texCoord = va_Texcoord;
            if (!staticDrawn())
            {
                gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
                return;
            }
            gl_Position = projectionMatrix * viewMatrix * vec4(staticWorld(va_Vertex), 1.0);
        }
    ";

    override string vertexShaderSrc() { return staticVsText; }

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

class StaticShadelessBackend: ShadelessBackend
{
    private string staticVsText =
    "
        #version 330 core
        precision highp float;

        uniform mat4 viewMatrix;
        uniform mat4 projectionMatrix;

        layout (location = 0) in vec3 va_Vertex;
        layout (location = 2) in vec2 va_Texcoord;
" ~ staticPlacementGLSL ~ "
        out vec2 texCoord;

        flat out vec4 instanceInformation;
        flat out float instanceHasInformation;

        void main()
        {
            texCoord = va_Texcoord;
            instanceInformation = ia_Information;
            instanceHasInformation = 1.0;
            if (!staticDrawn())
            {
                gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
                return;
            }
            gl_Position = projectionMatrix * viewMatrix * vec4(staticWorld(va_Vertex), 1.0);
        }
    ";

    override string vertexShaderSrc() { return staticVsText; }
    override string fragmentShaderSrc() { return instanceInformationFragment(super.fragmentShaderSrc()); }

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
