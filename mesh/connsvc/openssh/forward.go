package openssh

import (
	"context"
	"errors"
	"fmt"
	"net"
	"os/exec"
	"strconv"
	"strings"

	"sshmon/mesh/sshcore"
)

type forwardSpec struct {
	option, argument string
}

// Forward identifies a listener acknowledged by one specific ControlMaster.
// The same control path can be reused by a later master, which does not own it.
type Forward struct {
	master  *Master
	unlink  func()
	spec    forwardSpec
	ruleID  string
	address string
}

func (m *Master) StartForward(ctx context.Context, owner *sshcore.BusinessOwner, rule sshcore.PortForwardRule) (*Forward, error) {
	if err := owner.Enter(); err != nil {
		return nil, err
	}
	defer owner.Exit()
	f, err := m.startForward(ctx, rule)
	if err != nil {
		return nil, err
	}
	unlink, err := owner.Track(f)
	if err != nil {
		return nil, err
	}
	f.unlink = unlink
	return f, nil
}
func (m *Master) startForward(ctx context.Context, rule sshcore.PortForwardRule) (*Forward, error) {
	m.forwardMu.Lock()
	defer m.forwardMu.Unlock()
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if !m.reusable() {
		return nil, sshcore.ErrNotConnected
	}
	spec, address, err := makeForwardSpec(rule)
	if err != nil {
		return nil, err
	}
	if m.forwards[spec] != nil {
		return nil, errors.New("OpenSSH already owns this forwarding listener")
	}
	output, err := m.forwardControl("forward", spec)
	if err != nil {
		return nil, err
	}
	if spec.option == "-R" && rule.Kind == sshcore.ForwardKindRemote && rule.BindPort == 0 {
		port, err := strconv.Atoi(strings.TrimSpace(output))
		if err != nil || port <= 0 || port > 65535 {
			_, cancelErr := m.forwardControl("cancel", spec)
			return nil, errors.Join(errors.New("OpenSSH did not report an allocated remote port"), cancelErr)
		}
		address = net.JoinHostPort(rule.BindHost, strconv.Itoa(port))
	}
	forward := &Forward{master: m, spec: spec, ruleID: rule.ID, address: address}
	m.forwards[spec] = forward
	return forward, nil
}

func (f *Forward) Status() sshcore.PortForwardStatus {
	m := f.master
	m.forwardMu.Lock()
	defer m.forwardMu.Unlock()
	status := sshcore.PortForwardStatus{RuleID: f.ruleID, State: sshcore.ForwardStateStopped}
	if m.forwards[f.spec] == f && m.reusable() {
		status.State = sshcore.ForwardStateActive
		status.BoundAddress = f.address
	}
	return status
}

func (f *Forward) Close() error { return f.Stop(context.Background()) }
func (f *Forward) Stop(ctx context.Context) error {
	m := f.master
	m.forwardMu.Lock()
	defer m.forwardMu.Unlock()
	if m.forwards[f.spec] != f {
		return nil
	}
	if m.reusable() {
		if err := ctx.Err(); err != nil {
			return err
		}
		if _, err := m.forwardControl("cancel", f.spec); err != nil && m.reusable() {
			return err
		}
	}
	delete(m.forwards, f.spec)
	if f.unlink != nil {
		f.unlink()
	}
	return nil
}

func (m *Master) forwardControl(action string, spec forwardSpec) (string, error) {
	// Only scope invalidation tears down the master. Cancelling a single
	// caller could otherwise orphan a listener between install and ack.
	args := controlArguments(m.path, action)
	args = append(args, spec.option, spec.argument, "--", "localhost")
	cmd := exec.CommandContext(m.scope, m.manager.executable, args...)
	cmd.Env = controlEnvironment()
	output, err := cmd.Output()
	if err != nil {
		var exit *exec.ExitError
		if errors.As(err, &exit) && len(exit.Stderr) != 0 {
			return "", fmt.Errorf("OpenSSH %s forwarding: %w: %s", action, err, strings.TrimSpace(string(exit.Stderr)))
		}
		return "", fmt.Errorf("OpenSSH %s forwarding: %w", action, err)
	}
	return string(output), nil
}

func makeForwardSpec(rule sshcore.PortForwardRule) (forwardSpec, string, error) {
	bind, target := rule.BindSocketPath, rule.TargetSocketPath
	option := "-L"
	switch rule.Kind {
	case sshcore.ForwardKindRemote, sshcore.ForwardKindRemoteUnix:
		option = "-R"
	case sshcore.ForwardKindDynamicSOCKS5:
		option = "-D"
	}
	if strings.Contains(bind+target, ":") {
		return forwardSpec{}, "", errors.New("OpenSSH forwarding socket paths cannot contain ':'")
	}
	if bind == "" {
		port := rule.BindPort
		if port == 0 && option != "-R" {
			var err error
			port, err = chooseLocalForwardPort(rule.BindHost)
			if err != nil {
				return forwardSpec{}, "", err
			}
		}
		bind = net.JoinHostPort(rule.BindHost, strconv.Itoa(port))
	}
	argument := bind
	if option != "-D" {
		if target == "" {
			target = net.JoinHostPort(rule.TargetHost, strconv.Itoa(rule.TargetPort))
		}
		argument += ":" + target
	}
	return forwardSpec{option: option, argument: argument}, bind, nil
}

func chooseLocalForwardPort(bindHost string) (int, error) {
	// The OpenSSH CLI accepts port zero only for remote forwards. Get the
	// local port from the OS, then let OpenSSH bind it. A conflicting bind
	// won by another process is reported by the mux as a rule error.
	host := strings.Trim(bindHost, "[]")
	if host == "*" {
		host = ""
	}
	listener, err := net.Listen("tcp", net.JoinHostPort(host, "0"))
	if err != nil {
		return 0, err
	}
	return listener.Addr().(*net.TCPAddr).Port, listener.Close()
}
