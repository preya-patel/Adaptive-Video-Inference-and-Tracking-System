# Data

The videos are not in this repo. Download [MOT17](https://motchallenge.net/data/MOT17/) and unzip it here, so that
`data/MOT17/train/` exists.

`eval_slices/` lists which frames are used for testing: the second half of videos 02, 04 and 09. Run `make slices`
to cut them. `make profile` does this for you.
