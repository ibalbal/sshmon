package netd

// startWorker registers work before it can race with Close waiting for workers.
// Close cancels d.ctx under the same lock, so nothing can register afterwards.
func (d *Daemon) startWorker(work func()) bool {
	d.workerMu.Lock()
	defer d.workerMu.Unlock()
	if d.ctx.Err() != nil {
		return false
	}
	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		work()
	}()
	return true
}

func (d *Daemon) cancelWorkers() {
	d.workerMu.Lock()
	defer d.workerMu.Unlock()
	d.cancel()
}
