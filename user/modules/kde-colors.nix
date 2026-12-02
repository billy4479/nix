{
  lib,
  sources,
  flavor,
  accent,
}:
let
  palette = (lib.importJSON "${sources.palette}/palette.json").${flavor}.colors;
  rgb =
    name:
    let
      inherit (palette.${name}.rgb) r g b;
    in
    "${toString r},${toString g},${toString b}";

  foregrounds = {
    ForegroundActive = "peach";
    ForegroundInactive = "subtext0";
    ForegroundLink = accent;
    ForegroundNegative = "red";
    ForegroundNeutral = "yellow";
    ForegroundNormal = "text";
    ForegroundPositive = "green";
    ForegroundVisited = "mauve";
  };
  colorSet =
    normal: alternate: foregrounds:
    lib.mapAttrs (_: rgb) (
      foregrounds
      // {
        BackgroundNormal = normal;
        BackgroundAlternate = alternate;
        DecorationFocus = accent;
        DecorationHover = "surface1";
      }
    );
in
{
  "Colors:Button" = colorSet "surface0" accent foregrounds;
  "Colors:Complementary" = colorSet "mantle" "crust" foregrounds;
  "Colors:Header" = colorSet "mantle" "crust" foregrounds;
  "Colors:Header/Inactive" = colorSet "mantle" "crust" foregrounds;
  "Colors:Selection" = colorSet accent accent (
    lib.mapAttrs (_: _: if flavor == "latte" then "base" else "crust") foregrounds
  );
  "Colors:Tooltip" = colorSet "base" "crust" foregrounds;
  "Colors:View" = colorSet "base" "mantle" foregrounds;
  "Colors:Window" = colorSet "mantle" "crust" foregrounds;
}
