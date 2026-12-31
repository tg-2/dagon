/*
 * Backends for widgets drawn with instancing (see dagon.graphics.widgets): the vertex shader places each instance at
 * the position computed by WidgetPlacementProgram (attribute 4), rotated around the z axis (attribute 5).
 * WidgetBackend has the fragment shader of GeometryPassBackend (so subclasses can change it the same way),
 * WidgetShadowBackend the one of ShadowBackend, WidgetShadelessBackend the one of ShadelessBackend (transparent and
 * additive parts, e.g. of crystals, drawn in the transparent pass).
 * Widgets are cut out where the filtered alpha is below one half (see cutOut), for all other objects only alpha 0 is.
 * While they fade out with the distance, opaque parts are drawn with an ordered dither pattern (they are lit in the
 * deferred pass, so they cannot be blended), transparent parts are blended, and the shadow ends at half visibility.
 * StaticBackend, StaticShadowBackend and StaticShadelessBackend do the same for static objects (buildings,
 * StaticInstanceBuffer): rotation, scale, height above the ground and information of each instance.
 * OpenGL 3.3 core, using only features that are also in OpenGL ES 3.0 / WebGL 2.
 */
module dagon.graphics.materials.widget;

import derelict.opengl;
import dagon.graphics.light : LightManager, frustumIntersectsSphere;
import std.exception : enforce;
import std.string : indexOf, replace;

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
        layout (location = 4) in vec4 ia_Placement; // position, w = visibility (0: not drawn, see WidgetPlacementProgram)
        layout (location = 5) in vec4 ia_Widget;    // x, y, rotation around the z axis, 0

        vec3 widgetRotate(vec3 v)
        {
            float c = cos(ia_Widget.z), s = sin(ia_Widget.z);
            return vec3(c * v.x - s * v.y, s * v.x + c * v.y, v.z);
        }
";

// The textures of widgets have a transparent color. Where such a texture is filtered, alpha is between 0 and 1 and the edge
// of the visible part is at one half. (With a test for alpha 0, everything next to a visible texel is visible, too.)
private string cutOut(string fragmentShader)
{
    enum test = "if (diffuseColor.a == 0.0f)";
    enforce(fragmentShader.indexOf(test) >= 0, "widget: alpha test missing");
    return fragmentShader.replace(test, "if (diffuseColor.a < 0.5)");
}

// 4x4 ordered dithering: a visibility of 1 is above all thresholds, 0 below
private enum widgetDitherGLSL = "
        flat in float widgetVisibility;
        float ditherThreshold()
        {
            ivec2 p = ivec2(gl_FragCoord.xy) & 3;
            int q = p.x ^ p.y;
            int i = ((q & 1) << 3) | ((p.y & 1) << 2) | (q & 2) | ((p.y & 2) >> 1);
            return (float(i) + 0.5) / 16.0;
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
        // WIDGET::DrawWidgetList samples LightPoint at the placement.
        // One tint for all faces, including both sides of crossed foliage.
        uniform vec3 widgetBase;
        uniform int widgetCount;
        uniform vec4 widgetLights[8];
        flat out vec3 widgetTint;
        flat out float widgetVisibility;

        vec3 sampleWidget(vec3 root)
        {
            vec3 tint = widgetBase;
            for (int i=0; i<widgetCount; ++i) {
                vec4 posOuter = widgetLights[2*i];
                vec4 powerInner = widgetLights[2*i+1];
                vec3 delta = root - posOuter.xyz;
                float d2 = dot(delta,delta);
                if (d2 > posOuter.w) continue;
                // LightPoint (18011bc4) uses the fraction beyond the
                // inner squared range. Inside the core it adds full RGB.
                float amount = d2 < powerInner.w ? 1.0 :
                    1.0-(d2-powerInner.w)/max(posOuter.w-powerInner.w,0.0001);
                tint += powerInner.rgb*amount;
            }
            return roundEven(clamp(tint,0.0,1.0)*255.0)/255.0;
        }

        out vec2 texCoord;
        out vec3 eyePosition;
        out vec3 eyeNormal;

        out vec4 blurPosition;
        out vec4 prevPosition;

        void main()
        {
            texCoord = va_Texcoord;
            widgetVisibility = ia_Placement.w;
            if (ia_Placement.w <= 0.0) // not on the ground or too far away: degenerate triangle
            {
                eyeNormal = vec3(0.0, 0.0, 1.0);
                eyePosition = vec3(0.0);
                blurPosition = prevPosition = gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
                return;
            }
            widgetTint = sampleWidget(ia_Placement.xyz);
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

    override string fragmentShaderSrc()
    {
        // Preserve the winter mod's coating insertion point.
        // Position.w tags opaque widgets for both passes.
        return cutOut(super.fragmentShaderSrc())
            .replace("if (diffuseColor.a < 0.5)", "if (diffuseColor.a < 0.5 || widgetVisibility < ditherThreshold())")
            .replace("uniform vec4 information;", "uniform vec4 information; flat in vec3 widgetTint;" ~ widgetDitherGLSL)
            .replace("frag_color = vec4(diffuseColor.rgb, geomMask);", "frag_color = vec4(diffuseColor.rgb * widgetTint, geomMask);")
            .replace("frag_position = vec4(eyePosition, geomMask);", "frag_position = vec4(eyePosition, 2.0);");
    }

    private GLint baseLoc, countLoc, pointsLoc;
    private ulong lastFrame = ulong.max;

    // Called with this program bound. Uniforms persist across mesh groups.
    final void setWidgetLighting(RenderingContext* rc, LightManager manager, ulong frame)
    {
        if (lastFrame == frame || !rc.environment) return;
        lastFrame = frame;
        auto env = rc.environment;
        float direct = env.sunEnergy * (0.7071f / 3.14159265f);
        glUniform3f(baseLoc,env.ambientConstant.r + direct*env.sunColor.r,
                            env.ambientConstant.g + direct*env.sunColor.g,
                            env.ambientConstant.b + direct*env.sunColor.b);
        float[32] points = 0;
        float[4] scores = 0;
        int count = 0;
        if (manager) foreach (light; manager.lightSources.data) {
            // Standard Dagon lights (including lightning) remain in the
            // additive pass. Rank four visible classic lights per view.
            if (!(light.energy > 0) || light.innerRange < 0 ||
                !(light.radius > light.innerRange)) continue;
            if (!frustumIntersectsSphere(rc.frustum,light.position,light.radius)) continue;
            auto delta = light.position - rc.cameraPosition;
            float outer = light.radius*light.radius;
            float ratio = (delta.x*delta.x+delta.y*delta.y+delta.z*delta.z)/(25.0f*outer);
            if (ratio >= 2.0f) continue;
            float score = light.energy*(1.0f-0.5f*ratio);
            int slot = count;
            if (count < 4) ++count;
            else {
                slot = 0;
                foreach (j;1..4) if (scores[j]<scores[slot]) slot=j;
                if (score <= scores[slot]) continue;
            }
            scores[slot] = score;
            float power = light.energy*(ratio > 1.0f ? 2.0f-ratio : 1.0f);
            int n = slot*8;
            points[n] = light.position.x;
            points[n+1] = light.position.y;
            points[n+2] = light.position.z;
            points[n+3] = outer;
            points[n+4] = light.color.x*power;
            points[n+5] = light.color.y*power;
            points[n+6] = light.color.z*power;
            points[n+7] = light.innerRange*light.innerRange;
        }
        glUniform1i(countLoc,count);
        if (count) glUniform4fv(pointsLoc,2*count,points.ptr);
    }

    GLint viewMatrixLoc;

    this(Owner o)
    {
        super(o);
        viewMatrixLoc = glGetUniformLocation(shaderProgram, "viewMatrix");
        baseLoc = glGetUniformLocation(shaderProgram, "widgetBase");
        countLoc = glGetUniformLocation(shaderProgram, "widgetCount");
        pointsLoc = glGetUniformLocation(shaderProgram, "widgetLights[0]");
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
    override string fragmentShaderSrc() { return cutOut(super.fragmentShaderSrc()); }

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
        flat out float widgetVisibility;

        void main()
        {
            texCoord = va_Texcoord;
            widgetVisibility = ia_Placement.w;
            if (ia_Placement.w <= 0.0)
            {
                gl_Position = vec4(0.0, 0.0, 0.0, 1.0);
                return;
            }
            gl_Position = projectionMatrix * viewMatrix * vec4(ia_Placement.xyz + widgetRotate(va_Vertex), 1.0);
        }
    ";

    override string vertexShaderSrc() { return widgetVsText; }
    override string fragmentShaderSrc()
    {
        return super.fragmentShaderSrc()
            .replace("uniform vec4 information;", "uniform vec4 information; flat in float widgetVisibility;")
            .replace("col.a * alpha);", "col.a * alpha * widgetVisibility);");
    }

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
