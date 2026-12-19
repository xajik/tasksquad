#!/bin/bash
set -eu
cd "$(dirname "$0")"
node render.cjs
for i in 0 1 2; do
  ffmpeg -loglevel error -y -framerate 1/5 -start_number $((10*i)) -i "frames/%02d.png" -f lavfi -i "aevalsrc=0.07*exp(-3*mod(t\,1.25))*(sin(2*PI*220*t)+0.7*sin(2*PI*330*t)+0.5*sin(2*PI*(440+110*mod(floor(t/1.25)\,3))*t)):s=48000:d=15" -vf "scale=2160:-1,zoompan=z='1+0.04*mod(on,150)/150':x='iw/2-iw/zoom/2':y='ih/2-ih/zoom/2':d=150:s=1080x1920:fps=30,fade=in:d=0.2,fade=out:st=14.6:d=0.4,format=yuv420p" -t 15 -c:v libx264 -crf 17 -preset veryfast -c:a aac -b:a 128k -ac 2 -movflags +faststart "video/0$((i+1)).mp4"
done
