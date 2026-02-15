package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	pluginapi "k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1"
)

const devicePluginPath = "/var/lib/kubelet/device-plugins"

// ResourceConfig defines a single resource type the plugin advertises.
type ResourceConfig struct {
	Name  string `json:"name"`  // e.g. "vision/stream"
	Count int    `json:"count"` // e.g. 6
}

// plugin implements the DevicePlugin gRPC interface for one resource type.
type plugin struct {
	pluginapi.UnimplementedDevicePluginServer
	resourceName string
	socketName   string
	socketPath   string
	devices      []*pluginapi.Device
	server       *grpc.Server
}

func newPlugin(cfg ResourceConfig) *plugin {
	devices := make([]*pluginapi.Device, cfg.Count)
	for i := range cfg.Count {
		devices[i] = &pluginapi.Device{
			ID:     fmt.Sprintf("%s-%d", sanitize(cfg.Name), i),
			Health: pluginapi.Healthy,
		}
	}

	socketName := sanitize(cfg.Name) + ".sock"
	return &plugin{
		resourceName: cfg.Name,
		socketName:   socketName,
		socketPath:   filepath.Join(devicePluginPath, socketName),
		devices:      devices,
	}
}

func (p *plugin) GetDevicePluginOptions(_ context.Context, _ *pluginapi.Empty) (*pluginapi.DevicePluginOptions, error) {
	return &pluginapi.DevicePluginOptions{}, nil
}

func (p *plugin) ListAndWatch(_ *pluginapi.Empty, stream pluginapi.DevicePlugin_ListAndWatchServer) error {
	if err := stream.Send(&pluginapi.ListAndWatchResponse{Devices: p.devices}); err != nil {
		return err
	}
	<-stream.Context().Done()
	return nil
}

func (p *plugin) Allocate(_ context.Context, req *pluginapi.AllocateRequest) (*pluginapi.AllocateResponse, error) {
	resp := &pluginapi.AllocateResponse{}
	for range req.ContainerRequests {
		resp.ContainerResponses = append(resp.ContainerResponses, &pluginapi.ContainerAllocateResponse{})
	}
	return resp, nil
}

func (p *plugin) GetPreferredAllocation(_ context.Context, _ *pluginapi.PreferredAllocationRequest) (*pluginapi.PreferredAllocationResponse, error) {
	return &pluginapi.PreferredAllocationResponse{}, nil
}

func (p *plugin) PreStartContainer(_ context.Context, _ *pluginapi.PreStartContainerRequest) (*pluginapi.PreStartContainerResponse, error) {
	return &pluginapi.PreStartContainerResponse{}, nil
}

func (p *plugin) start() error {
	os.Remove(p.socketPath)

	sock, err := net.Listen("unix", p.socketPath)
	if err != nil {
		return fmt.Errorf("listen %s: %w", p.socketPath, err)
	}

	p.server = grpc.NewServer()
	pluginapi.RegisterDevicePluginServer(p.server, p)
	go p.server.Serve(sock)

	// Wait for socket to be ready.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	conn, err := grpc.DialContext(ctx, "unix:"+p.socketPath,
		grpc.WithTransportCredentials(insecure.NewCredentials()),
		grpc.WithBlock(),
	)
	if err != nil {
		return fmt.Errorf("dial self (%s): %w", p.resourceName, err)
	}
	conn.Close()

	// Register with kubelet.
	kubeletConn, err := grpc.DialContext(ctx, "unix:"+filepath.Join(devicePluginPath, "kubelet.sock"),
		grpc.WithTransportCredentials(insecure.NewCredentials()),
		grpc.WithBlock(),
	)
	if err != nil {
		return fmt.Errorf("dial kubelet: %w", err)
	}
	defer kubeletConn.Close()

	_, err = pluginapi.NewRegistrationClient(kubeletConn).Register(ctx, &pluginapi.RegisterRequest{
		Version:      pluginapi.Version,
		Endpoint:     p.socketName,
		ResourceName: p.resourceName,
	})
	if err != nil {
		return fmt.Errorf("register %s: %w", p.resourceName, err)
	}
	return nil
}

func (p *plugin) stop() {
	if p.server != nil {
		p.server.Stop()
	}
	os.Remove(p.socketPath)
}

// sanitize converts "vision/stream" → "vision-stream" for socket filenames.
func sanitize(name string) string {
	return strings.NewReplacer("/", "-", ".", "-").Replace(name)
}

func main() {
	configJSON := os.Getenv("VISION_RESOURCES")
	if configJSON == "" {
		fmt.Fprintln(os.Stderr, "VISION_RESOURCES env var is required")
		fmt.Fprintln(os.Stderr, `example: [{"name":"vision/stream","count":6},{"name":"vision/fragment","count":12}]`)
		os.Exit(1)
	}

	var resources []ResourceConfig
	if err := json.Unmarshal([]byte(configJSON), &resources); err != nil {
		fmt.Fprintf(os.Stderr, "failed to parse VISION_RESOURCES: %v\n", err)
		os.Exit(1)
	}

	var plugins []*plugin
	var wg sync.WaitGroup

	for _, cfg := range resources {
		p := newPlugin(cfg)
		plugins = append(plugins, p)

		wg.Add(1)
		go func() {
			defer wg.Done()
			if err := p.start(); err != nil {
				fmt.Fprintf(os.Stderr, "failed to start %s: %v\n", cfg.Name, err)
				os.Exit(1)
			}
			fmt.Printf("registered %s (count=%d)\n", cfg.Name, cfg.Count)
		}()
	}
	wg.Wait()
	fmt.Println("vision device plugin ready")

	sig := make(chan os.Signal, 1)
	signal.Notify(sig, syscall.SIGTERM, syscall.SIGINT)
	<-sig

	fmt.Println("shutting down")
	for _, p := range plugins {
		p.stop()
	}
}
