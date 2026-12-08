{
  rotateMonitor ? false,
}:
{
  "DP-1" = {
    width = 2560;
    height = 1440;
    refresh = 169.831;
    greeterRefresh = 170;
    scale = 1;
    rotation = 0;
    x = if rotateMonitor then 1080 else 1920;
    y = 0;
  };
  "DP-2" = {
    width = 1920;
    height = 1080;
    refresh = 74.986;
    greeterRefresh = 75;
    scale = 1;
    rotation = if rotateMonitor then 90 else 0;
    x = 0;
    y = 0;
  };
}
