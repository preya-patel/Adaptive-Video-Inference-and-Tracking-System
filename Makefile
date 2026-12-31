.PHONY: slices deploy profile reconfig capacity calibrate ramp bursty drift report

PYTHON ?= .venv/bin/python3

# Cut the MOT17 videos into development and test slices
slices:
	$(PYTHON) pipeline/build_slices.py

# Build the image and deploy the pipeline, Prometheus and Grafana to k3s
deploy:
	bash scripts/run_profiling.sh image deploy

# All latency, throughput and cost measurements (about 5 hours)
profile:
	bash scripts/run_profiling.sh

# Time how long it takes to scale 1 -> 3 replicas and to switch 640 <-> 1280 px
reconfig:
	$(PYTHON) scripts/measure_reconfig.py

# Max frames/s within the SLO of one replica, then the capacity table
PROBE_ARGS = --resume
capacity:
	$(PYTHON) -m profiling.k8s_profile long $(PROBE_ARGS)
	$(PYTHON) -m profiling.k8s_profile long $(PROBE_ARGS) --long-variant yolo26n-pt-imgsz640 --long-cores 1
	$(PYTHON) -m profiling.k8s_profile long $(PROBE_ARGS) --long-cores 1 --long-seconds 60 \
	  --long-variant yolo26n-pt-imgsz1280 yolo26n-onnx-imgsz640 yolo26n-onnx-int8-imgsz640 fasterrcnn-mv3-320
	$(PYTHON) -m profiling.capacity_table

# Check the capacities the optimizer uses (run once before make ramp)
calibrate:
	bash scripts/run_profiling.sh image deploy restore
	$(PYTHON) -m autoscaler.calibrate

# Optimizer, static-high and static-low on the ramp trace, then all figures
ramp:
	$(PYTHON) -m autoscaler.run --trace ramp --resume

# Same three runs with sudden spikes
bursty:
	$(PYTHON) -m autoscaler.run --trace bursty --resume

# Switch from fixed cameras to moving cameras halfway
drift:
	$(PYTHON) -m autoscaler.run --trace drift --resume

# Redo all load tables and figures from finished runs
report:
	$(PYTHON) -m autoscaler.run --trace ramp --only analyze
	$(PYTHON) -m autoscaler.run --trace bursty --only analyze
	$(PYTHON) -m autoscaler.run --trace drift --only analyze
