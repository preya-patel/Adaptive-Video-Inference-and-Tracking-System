# Adaptive Video Inference and Tracking System

This system finds and follows people in video. It runs on Kubernetes and adjusts itself as traffic changes:
it switches between a fast detector (640 px) and an accurate one (1280 px), and adds or removes copies.

![People tracked across frames](docs/tracking.gif)

## Main result

We sent a 10-minute load that climbs from about 2 to 35 frames per second and back down. The goal was to answer
each frame within 324 ms.

| | Adaptive | Always 1280 px | Always 640 px |
|---|---|---|---|
| Frames answered in time | **99.1%** | 28.1% | 98.0% |
| Compute used (core-seconds) | 3,892 | 7,809 | **3,602** |
| Tracking accuracy (HOTA) | **37.1** | 30.7 | 36.8 |

It used half the compute of always running at 1280 px. Against always running at 640 px, it was slightly more
accurate and more often on time, for 8% more compute.

![Autoscaler dashboard during the run, sped up](docs/autoscaler_dashboard.gif)

*The live Grafana dashboard during a run, sped up 18x.*

## How it works

```mermaid
flowchart LR
    V[Video frames] --> R[Frame router]
    R --> A[Detector 640 px<br/>1 core each]
    R --> B[Detector 1280 px<br/>3 cores each]
    A --> T[Tracker]
    B --> T
    T --> O[People with IDs]
    R -. frame rate .-> P[Prometheus]
    P -.-> S[Autoscaler<br/>every 15 s]
    S -. picks resolution<br/>and copies .-> R
```

Every 15 seconds the autoscaler:

1. Reads the frame rate from Prometheus and predicts the next rate (highest recent rate x 1.2)
2. Picks 1280 px if it can keep up within 12 cores, otherwise 640 px
3. Picks the fewest copies that can handle the load
4. Applies the change through the Kubernetes API, without stopping the service

## Project stages

| Stage | Folder | What it does |
|---|---|---|
| 1. Data | `data/` | Where MOT17 goes, and which frames are used for testing |
| 2. Detection and tracking | `pipeline/` | Detects people, links them into tracks, scores the result, stores model versions |
| 3. Services | `services/` | Detector, tracker and evaluator as separate gRPC services, plus the frame router |
| 4. Deployment | `deployment/` | Kubernetes manifests, Prometheus and Grafana dashboards |
| 5. Load testing | `load_testing/` | Sends frames at a fixed rate and records the latency |
| 6. Profiling | `profiling/` | Measures speed, accuracy and cost of every setup |
| 7. Autoscaling | `autoscaler/` | Changes resolution and copies as the load changes |
| Results | `results/` | Tables and plots from every stage |

Also here: `scripts/` (setup and measurement scripts), `web/` (upload a video and see it tracked) and
`notebooks/` (a short walkthrough on one video).

## Results by stage

**Detection and tracking.** Over the seven MOT17 training videos, YOLO26n at 1280 px scored 41.4 HOTA with OC-SORT
and 41.3 with ByteTrack, against 36.3 at 640 px. A larger input helps because many people in MOT17 are small.
All models are pretrained; nothing was trained here.

**Profiling.** We tested 20 detector and tracker pairs at 34.9 frames per second, and 12 met the 324 ms limit.
The cheapest was YOLO26n at 640 px with ByteTrack: 6 cores, 156 ms (95th percentile) and 36.6 HOTA.

![Cost against accuracy](results/plots/cost_accuracy_pareto.png)

**Changing setup while running.** A new detector copy answers its first frame about 9 seconds after it is
requested. Switching resolution caused no errors in 1,495 frames.

**Autoscaling.** The table at the top is from the steady climb.

![Load, resolution, latency and cores over time](results/plots/load_ramp.png)

**Where it falls short**

- **Sudden spikes:** always running at 640 px did better (92.1% of frames on time against 66.3%). The autoscaler
  checks every 15 seconds and a new copy takes about 9 more, so it reacts too late.
- **Mostly 640 px in practice:** only 2.4% of frames in the main run used 1280 px, because 1280 px runs out of
  capacity early on a CPU-only machine.
- **One run per setup:** each load test was run once, with a fixed random seed.

## Run it

You need Ubuntu 24.04. The measurements used one CPU-only machine with 16 cores and 32 GB of memory.

**1. Get the code and data**

```bash
sudo apt-get update && sudo apt-get install -y git python3-venv unzip make tmux libgl1 libglib2.0-0t64
git clone https://github.com/preya-patel/Adaptive-Video-Inference-and-Tracking-System.git
cd Adaptive-Video-Inference-and-Tracking-System
wget https://motchallenge.net/data/MOT17.zip && unzip -q MOT17.zip -d data && rm MOT17.zip
```

**2. Set up Python**

```bash
python3 -m venv .venv
source .venv/bin/activate
pip install "torch==2.9.1" "torchvision==0.24.1" --index-url https://download.pytorch.org/whl/cpu
pip install -r requirements.txt -r requirements-serve.txt "ultralytics==8.4.214" \
  --extra-index-url https://download.pytorch.org/whl/cpu
```

**3. Detection and tracking only (no Kubernetes)**

```bash
cd pipeline && python run_benchmark.py
```

**4. The full system**

```bash
curl -sSL https://get.docker.com/ | sudo sh && sudo usermod -aG docker $USER    # then log in again
curl -sfL https://get.k3s.io | INSTALL_K3S_EXEC="--write-kubeconfig-mode 644" sh -
mkdir -p ~/.kube && cp /etc/rancher/k3s/k3s.yaml ~/.kube/config

make profile      # build, deploy and measure everything (about 5 hours, use tmux)
make reconfig     # time scaling and switching
make capacity     # frames per second one copy can handle
make calibrate    # check those numbers before autoscaling
make ramp         # autoscaler against the two fixed setups
make bursty       # the same with sudden spikes
make drift        # fixed cameras, then moving cameras
```

To see the dashboard, run `kubectl -n mot17 port-forward svc/grafana 3000:3000` and open http://localhost:3000
(`admin` / `admin`).

**5. Web demo**

```bash
pip install fastapi uvicorn python-multipart
python web/app.py      # then open http://127.0.0.1:8001
```

## Built with

Python, PyTorch, Ultralytics YOLO, ByteTrack, OC-SORT, ONNX Runtime, gRPC, Docker, Kubernetes (k3s), MinIO,
Prometheus, Grafana

## Credits

Built by Preya Patel and Sree Bhargavi Balija at the University of Missouri. Sree wrote most of the detection and
tracking pipeline and the first version of the services and Kubernetes setup. Preya wrote the profiling, the
autoscaler and the web demo, and moved the system onto the test machine.

Video and labels come from [MOT17](https://motchallenge.net/data/MOT17/).
