# Scenery assets

All files in this folder come from [Poly Haven](https://polyhaven.com) and are **CC0** (public domain):
free to use and share, and no credit is required. We credit them anyway.

| Folder | Asset | Used for |
|---|---|---|
| `sky/` | [Spiaggia di Mondello](https://polyhaven.com/a/spiaggia_di_mondello) (HDRI, 1K) | sky and ambient light |
| `sand/` | [Coast Sand 01](https://polyhaven.com/a/coast_sand_01) (1K: colour, normal, roughness) | sand around the survey area |
| `rocks/` | [Boulder 01](https://polyhaven.com/a/boulder_01) (glTF, 1K textures) | rocks; its texture also colours the cliffs |
| `driftwood/` | [Dead Tree Trunk 02](https://polyhaven.com/a/dead_tree_trunk_02) (glTF, 1K textures) | driftwood; its texture also colours the sand fence |

Everything else is built in code in `scenery.gd`: the sea, the waves and foam, the dunes, the mountains,
the beach grass, the fence and the seagulls.

`.gdignore` stops the Godot editor from importing these files. `scenery.gd` loads them while the sim runs,
the same way `main.gd` loads the beach photos.
