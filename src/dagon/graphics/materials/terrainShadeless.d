/*
 * Base of the shadeless effects whose vertex shader puts vertices on the terrain (FrozenGroundBackend, VolcanoBackend):
 * the vertex shaders contain terrainHeightGlsl, setTerrain binds the terrain of the current frame.
 * The fragment shader is the one of ShadelessBackend.
 */
module dagon.graphics.materials.terrainShadeless;

import derelict.opengl;

import dagon.core.ownership;
import dagon.graphics.rc;
import dagon.graphics.materials.generic;
import dagon.graphics.materials.shadeless: ShadelessBackend;
import dagon.graphics.particleInstances: ParticleTable;

abstract class TerrainShadelessBackend: ShadelessBackend
{
    GLint mapLoc, mapColumnsLoc, mapRowsLoc, mapNLoc, mapMLoc, displacementLoc;

    enum mapUnit = 1, displacementUnit = 2; // (0: diffuse texture)

    this(Owner o)
    {
        super(o);
        mapLoc = glGetUniformLocation(shaderProgram, "map");
        mapColumnsLoc = glGetUniformLocation(shaderProgram, "mapColumns");
        mapRowsLoc = glGetUniformLocation(shaderProgram, "mapRows");
        mapNLoc = glGetUniformLocation(shaderProgram, "mapN");
        mapMLoc = glGetUniformLocation(shaderProgram, "mapM");
        displacementLoc = glGetUniformLocation(shaderProgram, "displacement");
    }

    // (the backend is bound) the terrain of the current frame: the map table (TerrainMapTable in sacengine) and
    // the terrain displacement texture; once per bind
    final void setTerrain(ParticleTable map, int mapColumns, int mapRows, int mapN, int mapM, GLuint displacementTexture)
    {
        map.bind(mapUnit); glUniform1i(mapLoc, mapUnit);
        glUniform1i(mapColumnsLoc, mapColumns);
        glUniform1i(mapRowsLoc, mapRows);
        glUniform1i(mapNLoc, mapN);
        glUniform1i(mapMLoc, mapM);
        glActiveTexture(GL_TEXTURE0 + displacementUnit);
        glBindTexture(GL_TEXTURE_2D, displacementTexture);
        glUniform1i(displacementLoc, displacementUnit);
        glActiveTexture(GL_TEXTURE0);
    }

    override void unbind(GenericMaterial mat, RenderingContext* rc)
    {
        static foreach (unit; [displacementUnit, mapUnit])
        {
            glActiveTexture(GL_TEXTURE0 + unit);
            glBindTexture(GL_TEXTURE_2D, 0);
        }
        glActiveTexture(GL_TEXTURE0);
        super.unbind(mat, rc);
    }
}
