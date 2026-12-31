# Aurora One

![Aurora One at blue hour](One.png)

**Engineering notes** · A cold-weather camera for the northern lights.

## Firmware
Keep the lens clear when the temperature drops below freezing.

```python
def capture(temp_c):
    if temp_c < 0:
        heater.enable()
    return camera.expose(seconds=3, iso=1600)
```

## Assembly
```mermaid
flowchart LR
    A[Sensor] --> B[Controller]
    B --> C[Lens heater]
    B --> D[Shutter]
    style B fill:#56234e,stroke:#ff80cd,color:#fff
```

## Enclosure
[Inspect the 3D model](Aurora-One.stl)

## Cold chamber
[Open the test report](Cold-Chamber.html)
