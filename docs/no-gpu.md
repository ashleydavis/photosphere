# Running without the graphics card with --no-gpu

`--no-gpu` on the app's command line makes Photosphere draw its window without the graphics card for one run. Use it when the window stays blank or the app closes by itself, because a fault in the graphics card's driver can crash the part of the app that draws the page. Drawing is slower with it, so leave it off when the app works.

| Platform | What `--no-gpu` does |
|---|---|
| Linux | The processor does the drawing, through Mesa's software drawing, and the graphics card's driver is not loaded. It needs Mesa's EGL library (`libegl-mesa0` on Debian and Ubuntu). |
| Windows | WebView2 draws without the graphics card. |
| MacOS | The app starts as normal and prints that the option has no effect, because the system's web view chooses how it draws. |

The option is Ziggy's. See Ziggy's [Running without the graphics card](https://github.com/ashleydavis/ziggy/blob/main/docs/user-guide/no-gpu.md) guide.

## Starting the installed app with it

Linux:

```
photosphere --no-gpu
```

Windows, from the folder that holds the app:

```
photosphere.exe --no-gpu
```

## Starting a development build with it

Use `linux` or `windows` for the operating system you are on:

```
bun run linux -- --no-gpu
```

The smoke tests start the app with `--no-gpu` on Linux and Windows.
