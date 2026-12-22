/*
 * Pixel-perfect drawing of 2D forms: a form is drawn at its native size into a texture (FormTarget, with premultiplied
 * alpha, see RenderingContext.premultipliedAlpha), then the texture is drawn scaled to the screen (FormCompositeBackend)
 * with nearest, linear or "sharp bilinear" filtering (nearest inside the texels, linear only at their edges, so that the
 * pixels stay crisp and even at non-integer scales).
 * OpenGL 3.3 core, using only features that are also in OpenGL ES 3.0 / WebGL 2.
 */
module dagon.graphics.formTarget;

import std.stdio;

import dlib.math.vector;
import dlib.math.matrix;
import dlib.math.transformation;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.rc;

enum FormFilter
{
    sharpBilinear,
    nearest,
    linear,
}

class FormTarget: Owner
{
    GLuint fbo, texture;
    int textureWidth = 0, textureHeight = 0; // (grows to the largest form drawn)
    int width, height; // of the form drawn now

    private GLint[4] savedViewport;
    private GLint savedReadFramebuffer, savedDrawFramebuffer;
    private GLfloat[4] savedClearColor;
    private GLboolean savedScissorTest;

    this(Owner o)
    {
        super(o);
        glGenFramebuffers(1, &fbo);
        glGenTextures(1, &texture);
    }

    ~this()
    {
        glDeleteTextures(1, &texture);
        glDeleteFramebuffers(1, &fbo);
    }

    private void reserve(int w, int h)
    {
        if (w <= textureWidth && h <= textureHeight) return;
        textureWidth = w > textureWidth ? w : textureWidth;
        textureHeight = h > textureHeight ? h : textureHeight;
        glBindTexture(GL_TEXTURE_2D, texture);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, textureWidth, textureHeight, 0, GL_RGBA, GL_UNSIGNED_BYTE, null);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR); // (the shader selects nearest or linear)
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glBindTexture(GL_TEXTURE_2D, 0);
        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, texture, 0);
        auto status = glCheckFramebufferStatus(GL_FRAMEBUFFER);
        if (status != GL_FRAMEBUFFER_COMPLETE) writeln("FormTarget: framebuffer incomplete: ", status);
        glBindFramebuffer(GL_FRAMEBUFFER, 0);
    }

    // start drawing a form of w×h pixels: rc is the context to draw it with (y down, like the 2D pass)
    void begin(int w, int h, RenderingContext* screen, RenderingContext* rc)
    {
        glGetIntegerv(GL_VIEWPORT, savedViewport.ptr);
        glGetIntegerv(GL_READ_FRAMEBUFFER_BINDING, &savedReadFramebuffer);
        glGetIntegerv(GL_DRAW_FRAMEBUFFER_BINDING, &savedDrawFramebuffer);
        glGetFloatv(GL_COLOR_CLEAR_VALUE, savedClearColor.ptr);
        savedScissorTest = glIsEnabled(GL_SCISSOR_TEST);
        reserve(w, h);
        width = w;
        height = h;
        glBindFramebuffer(GL_FRAMEBUFFER, fbo);
        glDisable(GL_SCISSOR_TEST);
        glViewport(0, 0, textureWidth, textureHeight);
        glClearColor(0.0f, 0.0f, 0.0f, 0.0f);
        glClear(GL_COLOR_BUFFER_BIT);
        glViewport(0, 0, w, h);
        *rc = *screen;
        rc.projectionMatrix = orthoMatrix(0.0f, w, h, 0.0f, 0.0f, 100.0f);
        rc.viewMatrix = Matrix4x4f.identity;
        rc.modelViewMatrix = Matrix4x4f.identity;
        rc.premultipliedAlpha = true;
    }

    void end()
    {
        glBindFramebuffer(GL_READ_FRAMEBUFFER, savedReadFramebuffer);
        glBindFramebuffer(GL_DRAW_FRAMEBUFFER, savedDrawFramebuffer);
        glViewport(savedViewport[0], savedViewport[1], savedViewport[2], savedViewport[3]);
        glClearColor(savedClearColor[0], savedClearColor[1], savedClearColor[2], savedClearColor[3]);
        if (savedScissorTest) glEnable(GL_SCISSOR_TEST);
        else glDisable(GL_SCISSOR_TEST);
    }
}

class FormCompositeBackend: Owner
{
    private string vsText = "
        #version 330 core
        precision highp float;

        uniform mat4 projectionMatrix;
        uniform mat4 modelViewMatrix;
        uniform vec2 position;     // screen rectangle of the form
        uniform vec2 size;
        uniform vec2 formSize;     // form size in pixels of the texture

        layout (location = 0) in vec2 va_Vertex; // 0..1

        out vec2 formCoord;        // 0..formSize, y down

        void main()
        {
            formCoord = va_Vertex * formSize;
            gl_Position = projectionMatrix * modelViewMatrix * vec4(position + va_Vertex * size, 0.0, 1.0);
        }
    ";

    private string fsText = "
        #version 330 core
        precision highp float;

        uniform sampler2D formTexture;
        uniform vec2 formTextureSize; // of the whole texture
        uniform vec2 formSize;
        uniform int filterMode;    // 0: sharp bilinear, 1: nearest, 2: linear
        uniform float alpha;

        in vec2 formCoord;
        out vec4 frag_color;

        void main()
        {
            vec2 texel = vec2(formCoord.x, formSize.y - formCoord.y); // (the form was drawn y down)
            vec2 scale = 1.0 / max(fwidth(texel), vec2(1e-6)); // screen pixels per texel
            if (filterMode == 0)
            {
                vec2 region = max(vec2(0.0), 0.5 - 0.5 / scale);
                vec2 fromCenter = fract(texel) - 0.5;
                texel = floor(texel) + 0.5 + (fromCenter - clamp(fromCenter, -region, region)) * scale;
            }
            else if (filterMode == 1)
                texel = floor(texel) + 0.5;
            frag_color = texture(formTexture, texel / formTextureSize) * alpha; // (premultiplied)
        }
    ";

    GLuint vertexShader, fragmentShader, shaderProgram;
    GLuint vao, vbo;
    GLint projectionMatrixLoc, modelViewMatrixLoc, positionLoc, sizeLoc, formSizeLoc;
    GLint formTextureLoc, textureSizeLoc, filterModeLoc, alphaLoc;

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
                writeln(name, " shader error (FormCompositeBackend):");
                writeln(log[0 .. logSize]);
            }
            return shader;
        }
        vertexShader = compile(GL_VERTEX_SHADER, vsText, "vertex");
        fragmentShader = compile(GL_FRAGMENT_SHADER, fsText, "fragment");
        shaderProgram = glCreateProgram();
        glAttachShader(shaderProgram, vertexShader);
        glAttachShader(shaderProgram, fragmentShader);
        glLinkProgram(shaderProgram);
        projectionMatrixLoc = glGetUniformLocation(shaderProgram, "projectionMatrix");
        modelViewMatrixLoc = glGetUniformLocation(shaderProgram, "modelViewMatrix");
        positionLoc = glGetUniformLocation(shaderProgram, "position");
        sizeLoc = glGetUniformLocation(shaderProgram, "size");
        formSizeLoc = glGetUniformLocation(shaderProgram, "formSize");
        formTextureLoc = glGetUniformLocation(shaderProgram, "formTexture");
        textureSizeLoc = glGetUniformLocation(shaderProgram, "formTextureSize");
        filterModeLoc = glGetUniformLocation(shaderProgram, "filterMode");
        alphaLoc = glGetUniformLocation(shaderProgram, "alpha");

        static immutable float[12] quad = [0, 0, 1, 0, 1, 1, 0, 0, 1, 1, 0, 1];
        glGenVertexArrays(1, &vao);
        glGenBuffers(1, &vbo);
        glBindVertexArray(vao);
        glBindBuffer(GL_ARRAY_BUFFER, vbo);
        glBufferData(GL_ARRAY_BUFFER, quad.sizeof, quad.ptr, GL_STATIC_DRAW);
        glEnableVertexAttribArray(0);
        glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, null);
        glBindVertexArray(0);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
    }

    ~this()
    {
        glDeleteVertexArrays(1, &vao);
        glDeleteBuffers(1, &vbo);
        glDeleteProgram(shaderProgram);
        glDeleteShader(vertexShader);
        glDeleteShader(fragmentShader);
    }

    // draw the form of the target at the screen rectangle (position, size), premultiplied alpha
    void draw(FormTarget target, Vector2f position, Vector2f size, FormFilter filter, float alpha, RenderingContext* rc)
    {
        glUseProgram(shaderProgram);
        glUniformMatrix4fv(projectionMatrixLoc, 1, GL_FALSE, rc.projectionMatrix.arrayof.ptr);
        glUniformMatrix4fv(modelViewMatrixLoc, 1, GL_FALSE, rc.viewMatrix.arrayof.ptr);
        glUniform2f(positionLoc, position.x, position.y);
        glUniform2f(sizeLoc, size.x, size.y);
        glUniform2f(formSizeLoc, target.width, target.height);
        glUniform2f(textureSizeLoc, target.textureWidth, target.textureHeight);
        glUniform1i(filterModeLoc, cast(int)filter);
        glUniform1f(alphaLoc, alpha);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, target.texture);
        glUniform1i(formTextureLoc, 0);
        glEnable(GL_BLEND);
        glBlendFunc(GL_ONE, GL_ONE_MINUS_SRC_ALPHA);
        glBindVertexArray(vao);
        glDrawArrays(GL_TRIANGLES, 0, 6);
        glBindVertexArray(0);
        glBindTexture(GL_TEXTURE_2D, 0);
        glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
        glDisable(GL_BLEND);
        glUseProgram(0);
    }
}
