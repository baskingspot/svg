//! raster with a larger side_max, for the old renderer. It takes its limit from
//! there, and the images of the suite are up to 500 pixels wide.

const raster = @import("real");

pub const Cap = raster.Cap;
pub const Command = raster.Command;
pub const coordinate_max = raster.coordinate_max;
pub const fill = raster.fill;
pub const Join = raster.Join;
pub const Mask = raster.Mask;
pub const Pen = raster.Pen;
pub const Point = raster.Point;
pub const Rule = raster.Rule;

pub const side_max = 500;
pub const stroke = raster.stroke;
pub const Workspace = raster.Workspace;
